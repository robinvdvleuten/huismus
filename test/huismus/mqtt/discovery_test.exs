defmodule Huismus.Mqtt.DiscoveryTest do
  use ExUnit.Case, async: true

  alias Huismus.Mqtt.Discovery

  test "parses 4-segment and 5-segment discovery topics and ignores others" do
    assert {:ok, %{component: "sensor", node_id: nil, object_id: "temp"}} =
             Discovery.parse_topic("homeassistant/sensor/temp/config")

    assert {:ok, %{component: "sensor", node_id: "0x00158d", object_id: "humidity"}} =
             Discovery.parse_topic("homeassistant/sensor/0x00158d/humidity/config")

    assert :ignore = Discovery.parse_topic("other/sensor/temp/config")
    assert :ignore = Discovery.parse_topic("homeassistant/sensor/temp/state")
    assert :ignore = Discovery.parse_topic("homeassistant/sensor/config")

    assert {:ok, %{component: "switch", node_id: nil, object_id: "plug"}} =
             Discovery.parse_topic("custom/switch/plug/config", "custom")
  end

  test "handles empty payload removal, invalid JSON, and unsupported components" do
    meta = %{component: "sensor", node_id: nil, object_id: "x"}
    assert :remove = Discovery.parse_config(meta, "")
    assert :remove = Discovery.parse_config(meta, "   ")
    assert {:error, :invalid_json} = Discovery.parse_config(meta, "{not json")
    assert {:error, :invalid_json} = Discovery.parse_config(meta, "[1, 2]")

    assert :ignore =
             Discovery.parse_config(
               %{component: "camera", node_id: nil, object_id: "cam"},
               ~s|{"topic":"cam/stream"}|
             )

    assert :ignore =
             Discovery.parse_config(
               meta,
               ~s|{"device_class":"pressure","state_topic":"p"}|
             )
  end

  test "expands HA abbreviations and ~ base topic" do
    meta = %{component: "sensor", node_id: "dev1", object_id: "temp"}

    payload =
      JSON.encode!(%{
        "~" => "zigbee2mqtt/office",
        "dev_cla" => "temperature",
        "unit_of_meas" => "°C",
        "stat_t" => "~",
        "val_tpl" => "{{ value_json.temperature | round(1) }}",
        "avty" => [%{"t" => "zigbee2mqtt/bridge/state", "val_tpl" => "{{ value_json.state }}"}],
        "dev" => %{"ids" => ["z2m_0x123"], "name" => "Office Sensor", "mf" => "Aqara"}
      })

    assert {:ok, entity} = Discovery.parse_config(meta, payload)
    assert entity.device_uid == "z2m_0x123"
    assert entity.device_name == "Office Sensor"
    assert [%{kind: "temperature", state_topic: "zigbee2mqtt/office"}] = entity.capabilities

    assert [
             %{
               topic: "zigbee2mqtt/bridge/state",
               payload_available: "online",
               payload_not_available: "offline",
               value_template: "{{ value_json.state }}"
             }
           ] = entity.availability
  end

  test "extract_value supports value, dotted paths, bracket keys, and rejects Jinja control flow" do
    assert {:ok, "21.5"} = Discovery.extract_value(nil, " 21.5 ")
    assert {:ok, "ON"} = Discovery.extract_value("{{ value }}", "ON")

    assert {:ok, 21.5} =
             Discovery.extract_value(
               "{{ value_json.temperature | float }}",
               ~s|{"temperature":21.5}|
             )

    assert {:ok, 42} =
             Discovery.extract_value("{{ value_json.ENERGY.Power }}", ~s|{"ENERGY":{"Power":42}}|)

    assert {:ok, 7} =
             Discovery.extract_value("{{ value_json['a-b'][\"c\"] }}", ~s|{"a-b":{"c":7}}|)

    assert {:ok, nil} = Discovery.extract_value("{{ value_json.missing }}", ~s|{"other":1}|)

    assert :unsupported =
             Discovery.extract_value(
               "{% if value_json.x %}1{% else %}0{% endif %}",
               ~s|{"x":true}|
             )
  end

  test "maps sensor device classes and converts units" do
    cases = [
      {"temperature", "°F", "68", "temperature", 20.0},
      {"temperature", "K", "293.15", "temperature", 20.0},
      {"temperature", "°C", "21.45", "temperature", 21.45},
      {"humidity", "%", "55.5", "humidity", 0.555},
      {"battery", "%", "80", "battery", 0.8},
      {"illuminance", "lx", "150", "illuminance", 150},
      {"power", "kW", "1.5", "power", 1500.0},
      {"power", "mW", "2500", "power", 2.5},
      {"energy", "Wh", "1250", "energy", 1.25}
    ]

    for {class, unit, raw, kind, expected} <- cases do
      meta = %{component: "sensor", node_id: nil, object_id: class}

      config =
        JSON.encode!(%{
          "device_class" => class,
          "unit_of_measurement" => unit,
          "state_topic" => "t/#{class}"
        })

      {:ok, entity} = Discovery.parse_config(meta, config)
      {_ann, key_map} = Discovery.build_device([entity])
      assert Discovery.extract_report(key_map, "t/#{class}", raw) == %{kind => expected}
    end
  end

  test "maps binary sensors and inverts contact sensors" do
    meta = %{component: "binary_sensor", node_id: nil, object_id: "door"}

    {:ok, door} =
      Discovery.parse_config(
        meta,
        JSON.encode!(%{"device_class" => "door", "state_topic" => "d/state"})
      )

    {_ann, key_map} = Discovery.build_device([door])
    # HA ON = open -> Huismus contact: false (closed is true)
    assert Discovery.extract_report(key_map, "d/state", "ON") == %{"contact" => false}
    assert Discovery.extract_report(key_map, "d/state", "OFF") == %{"contact" => true}

    {:ok, leak} =
      Discovery.parse_config(
        %{component: "binary_sensor", node_id: nil, object_id: "leak"},
        JSON.encode!(%{"device_class" => "moisture", "state_topic" => "l/state"})
      )

    {_ann, leak_map} = Discovery.build_device([leak])
    assert Discovery.extract_report(leak_map, "l/state", "ON") == %{"water_leak" => true}
  end

  test "maps json-schema light and merges multi-key commands" do
    meta = %{component: "light", node_id: "z2m", object_id: "lamp"}

    config =
      JSON.encode!(%{
        "schema" => "json",
        "state_topic" => "z2m/lamp",
        "command_topic" => "z2m/lamp/set",
        "brightness" => true,
        "brightness_scale" => 254,
        "supported_color_modes" => ["color_temp"],
        "min_mireds" => 153,
        "max_mireds" => 500,
        "device" => %{"identifiers" => ["lamp-1"], "name" => "Desk Lamp"}
      })

    {:ok, entity} = Discovery.parse_config(meta, config)
    {ann, key_map} = Discovery.build_device([entity])

    assert %{
             uid: "lamp-1",
             name: "Desk Lamp",
             capabilities: [
               %{key: "on", kind: "on", settable: true},
               %{key: "brightness", kind: "brightness", settable: true},
               %{
                 key: "color_temperature",
                 kind: "color_temperature",
                 settable: true,
                 min: 2000,
                 max: 6536
               }
             ]
           } = ann

    assert Discovery.extract_report(
             key_map,
             "z2m/lamp",
             ~s|{"state":"ON","brightness":127,"color_temp":250}|
           ) == %{"on" => true, "brightness" => 0.5, "color_temperature" => 4000}

    assert {:ok, [{"z2m/lamp/set", json}]} =
             Discovery.build_commands(key_map, %{"on" => true, "brightness" => 0.5})

    assert JSON.decode!(json) == %{"state" => "ON", "brightness" => 127}

    assert {:ok, [{"z2m/lamp/set", json2}]} =
             Discovery.build_commands(key_map, %{"brightness" => 0})

    assert JSON.decode!(json2) == %{"state" => "OFF", "brightness" => 0}
  end

  test "maps default-schema light, cover, fan, climate, and event" do
    {:ok, light} =
      Discovery.parse_config(
        %{component: "light", node_id: nil, object_id: "strip"},
        JSON.encode!(%{
          "state_topic" => "strip/state",
          "command_topic" => "strip/set",
          "brightness_state_topic" => "strip/bri",
          "brightness_command_topic" => "strip/bri/set",
          "color_temp_state_topic" => "strip/ct",
          "color_temp_command_topic" => "strip/ct/set",
          "color_temp_kelvin" => true,
          "min_kelvin" => 2200,
          "max_kelvin" => 6500
        })
      )

    {_ann, lmap} = Discovery.build_device([light])
    assert Discovery.extract_report(lmap, "strip/bri", "255") == %{"brightness" => 1.0}
    assert Discovery.extract_report(lmap, "strip/ct", "3000") == %{"color_temperature" => 3000}

    assert {:ok, [{"strip/ct/set", "2200"}]} =
             Discovery.build_commands(lmap, %{"color_temperature" => 1800})

    {:ok, cover} =
      Discovery.parse_config(
        %{component: "cover", node_id: nil, object_id: "blind"},
        JSON.encode!(%{
          "position_topic" => "blind/pos",
          "set_position_topic" => "blind/set",
          "position_closed" => 100,
          "position_open" => 0
        })
      )

    {_ann, cmap} = Discovery.build_device([cover])
    assert Discovery.extract_report(cmap, "blind/pos", "25") == %{"position" => 0.75}
    assert {:ok, [{"blind/set", "75"}]} = Discovery.build_commands(cmap, %{"position" => 0.25})

    {:ok, fan} =
      Discovery.parse_config(
        %{component: "fan", node_id: nil, object_id: "fan"},
        JSON.encode!(%{
          "percentage_state_topic" => "fan/pct",
          "percentage_command_topic" => "fan/set",
          "speed_range_max" => 3
        })
      )

    {_ann, fmap} = Discovery.build_device([fan])
    assert {:ok, [{"fan/set", "2"}]} = Discovery.build_commands(fmap, %{"fan_speed" => 0.67})

    {:ok, climate} =
      Discovery.parse_config(
        %{component: "climate", node_id: nil, object_id: "trv"},
        JSON.encode!(%{
          "current_temperature_topic" => "trv/cur",
          "temperature_state_topic" => "trv/set_state",
          "temperature_command_topic" => "trv/set",
          "mode_state_topic" => "trv/mode",
          "mode_command_topic" => "trv/mode/set",
          "modes" => ["off", "heat", "fan_only"],
          "min_temp" => 5,
          "max_temp" => 30,
          "temp_step" => 0.5
        })
      )

    {cann, clmap} = Discovery.build_device([climate])
    assert Enum.find(cann.capabilities, &(&1.key == "thermostat_mode")).values == ["off", "heat"]

    assert {:ok, [{"trv/set", "21.5"}]} =
             Discovery.build_commands(clmap, %{"target_temperature" => 21.5})

    {:ok, button} =
      Discovery.parse_config(
        %{component: "event", node_id: nil, object_id: "btn"},
        JSON.encode!(%{
          "state_topic" => "btn/event",
          "event_types" => ["single", "double", "hold"]
        })
      )

    {bann, bmap} = Discovery.build_device([button])
    assert [%{key: "button", values: ["press", "double_press", "long_press"]}] = bann.capabilities

    assert Discovery.extract_report(bmap, "btn/event", ~s|{"event_type":"double"}|) == %{
             "button" => "double_press"
           }
  end

  test "disambiguates duplicate capability kinds on the same device" do
    {:ok, s1} =
      Discovery.parse_config(
        %{component: "switch", node_id: "relay", object_id: "left"},
        JSON.encode!(%{
          "state_topic" => "relay/left",
          "command_topic" => "relay/left/set",
          "device" => %{"identifiers" => ["relay-1"], "name" => "Dual Relay"}
        })
      )

    {:ok, s2} =
      Discovery.parse_config(
        %{component: "switch", node_id: "relay", object_id: "right"},
        JSON.encode!(%{
          "state_topic" => "relay/right",
          "command_topic" => "relay/right/set",
          "device" => %{"identifiers" => ["relay-1"], "name" => "Dual Relay"}
        })
      )

    {ann, _key_map} = Discovery.build_device([s1, s2])
    assert Enum.map(ann.capabilities, & &1.key) == ["on_left", "on_right"]
  end

  test "evaluates availability modes all, any, and latest with value templates" do
    base = %{
      "device_class" => "temperature",
      "state_topic" => "t",
      "availability" => [
        %{"topic" => "a", "value_template" => "{{ value_json.state }}"},
        %{"topic" => "b"}
      ]
    }

    meta = %{component: "sensor", node_id: nil, object_id: "t"}

    {:ok, all_e} =
      Discovery.parse_config(meta, JSON.encode!(Map.put(base, "availability_mode", "all")))

    {:ok, any_e} =
      Discovery.parse_config(meta, JSON.encode!(Map.put(base, "availability_mode", "any")))

    {:ok, latest_e} =
      Discovery.parse_config(meta, JSON.encode!(Map.put(base, "availability_mode", "latest")))

    topics = %{"a" => {~s|{"state":"online"}|, 1}, "b" => {"offline", 2}}
    assert Discovery.evaluate_availability([all_e], topics) == false
    assert Discovery.evaluate_availability([any_e], topics) == true
    assert Discovery.evaluate_availability([latest_e], topics) == false

    assert Discovery.evaluate_availability([all_e], %{
             "a" => {~s|{"state":"online"}|, 1},
             "b" => {"online", 2}
           }) == true
  end

  test "maps gas sensor units and preserves announced names on duplicate kinds" do
    for {unit, raw, expected} <- [
          {"m³", "1234.567", 1234.567},
          {"m3", "10.5", 10.5},
          {"L", "2500", 2.5},
          {"ft³", "100", 2.8317}
        ] do
      {:ok, entity} =
        Discovery.parse_config(
          %{component: "sensor", node_id: "p1", object_id: "gas"},
          JSON.encode!(%{
            "device_class" => "gas",
            "unit_of_measurement" => unit,
            "state_topic" => "p1/gas"
          })
        )

      {_ann, key_map} = Discovery.build_device([entity])
      assert Discovery.extract_report(key_map, "p1/gas", raw) == %{"gas" => expected}
    end

    # SlimmeLezer Mini multi-sensor device: multiple power & energy sensors + gas
    dev = %{
      "ids" => ["slimmelezer_mini"],
      "name" => "SlimmeLezer Mini",
      "cns" => [["mac", "AA:BB"]]
    }

    configs = [
      {"power_delivered", "Power Consumed", "power", "kW", "sl/sensor/power_delivered/state"},
      {"power_returned", "Power Produced", "power", "W", "sl/sensor/power_returned/state"},
      {"energy_t1", "Energy Consumed T1", "energy", "kWh", "sl/sensor/energy_t1/state"},
      {"energy_t2", "Energy Consumed T2", "energy", "kWh", "sl/sensor/energy_t2/state"},
      {"gas", "Gas Consumed", "gas", "m³", "sl/sensor/gas/state"}
    ]

    entities =
      for {obj, name, class, unit, topic} <- configs do
        {:ok, entity} =
          Discovery.parse_config(
            %{component: "sensor", node_id: "slimmelezer-mini", object_id: obj},
            JSON.encode!(%{
              "name" => name,
              "dev_cla" => class,
              "unit_of_meas" => unit,
              "stat_t" => topic,
              "dev" => dev
            })
          )

        entity
      end

    {ann, key_map} = Discovery.build_device(entities)
    assert ann.uid == "slimmelezer_mini"
    assert ann.name == "SlimmeLezer Mini"

    by_key = Map.new(ann.capabilities, &{&1.key, &1})
    assert by_key["power_power_delivered"].name == "Power Consumed"
    assert by_key["power_power_returned"].name == "Power Produced"
    assert by_key["energy_energy_t1"].name == "Energy Consumed T1"
    assert by_key["energy_energy_t2"].name == "Energy Consumed T2"
    refute Map.has_key?(by_key["gas"], :name)

    assert Discovery.extract_report(key_map, "sl/sensor/power_delivered/state", "1.25") ==
             %{"power_power_delivered" => 1250.0}

    assert Discovery.extract_report(key_map, "sl/sensor/gas/state", "3456.789") ==
             %{"gas" => 3456.789}
  end
end
