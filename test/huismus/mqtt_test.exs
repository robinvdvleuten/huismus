defmodule Huismus.MqttTest do
  # Shared embedded MQTT broker and Huismus.Home.
  use Huismus.DataCase, async: false

  import Huismus.MqttCase

  alias Huismus.{Home, Mqtt}

  setup do
    Mqtt.reset()
    Home.subscribe()
    Mqtt.subscribe()

    on_exit(fn ->
      Home.remove_entry("mqtt")
      Home.remove_entry("itho")
    end)
  end

  defp device(uid), do: Enum.find(Home.devices(), &(&1.uid == uid))

  test "publishes online birth message when a client subscribes to homeassistant/status" do
    {:ok, client} = connect(client_id: "z2m-birth-test")
    disconnect_on_exit(client)

    {:ok, [0]} = MqttX.Client.subscribe(client, "homeassistant/status", qos: 0)
    assert_receive {:mqtt, "homeassistant/status", "online"}, 1_000
  end

  test "merges multi-entity Zigbee2MQTT device and honors availability published before config" do
    {:ok, client} = connect(client_id: "z2m-test")
    disconnect_on_exit(client)

    # Availability arrives BEFORE discovery config (common Z2M startup order).
    :ok = MqttX.Client.publish(client, "z2m/bridge/state", ~s|{"state":"online"}|)
    assert_receive {:mqtt, %{last_seen: %DateTime{}}}, 1_000

    for {field, class, unit} <- [
          {"temperature", "temperature", "°C"},
          {"humidity", "humidity", "%"},
          {"battery", "battery", "%"}
        ] do
      payload =
        JSON.encode!(%{
          "device_class" => class,
          "unit_of_measurement" => unit,
          "state_topic" => "z2m/bath",
          "value_template" => "{{ value_json.#{field} }}",
          "availability" => [
            %{"topic" => "z2m/bridge/state", "value_template" => "{{ value_json.state }}"}
          ],
          "device" => %{"identifiers" => ["z2m_bath_1"], "name" => "Bath Sensor"}
        })

      :ok =
        MqttX.Client.publish(client, "homeassistant/sensor/z2m_bath_1/#{field}/config", payload)
    end

    assert_receive {:device_updated, id}, 1_000
    assert_receive {:availability_changed, %{device_id: ^id, available: true}}, 1_000

    :ok =
      MqttX.Client.publish(
        client,
        "z2m/bath",
        ~s|{"temperature":21.5,"humidity":65,"battery":90}|
      )

    assert_receive {:state_changed, %{device_id: ^id, key: "temperature", new: 21.5}}, 1_000
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", new: 0.65}}, 1_000
    assert_receive {:state_changed, %{device_id: ^id, key: "battery", new: 0.9}}, 1_000

    assert %{name: "Bath Sensor", available: true} = device("z2m_bath_1")

    :ok = MqttX.Client.publish(client, "z2m/bridge/state", ~s|{"state":"offline"}|)
    assert_receive {:availability_changed, %{device_id: ^id, available: false}}, 1_000
  end

  test "discovers json light, merges commands, handles missing subscriber, and removes on empty config" do
    {:ok, client} = connect(client_id: "z2m-light-test")
    disconnect_on_exit(client)
    {:ok, [0]} = MqttX.Client.subscribe(client, "z2m/lamp/set", qos: 0)

    config_topic = "homeassistant/light/lamp_1/config"

    payload =
      JSON.encode!(%{
        "schema" => "json",
        "state_topic" => "z2m/lamp",
        "command_topic" => "z2m/lamp/set",
        "brightness" => true,
        "device" => %{"identifiers" => ["lamp_1"], "name" => "Floor Lamp"}
      })

    :ok = MqttX.Client.publish(client, config_topic, payload)
    assert_receive {:device_updated, id}, 1_000
    assert_receive {:availability_changed, %{device_id: ^id, available: true}}, 1_000

    assert :ok = Home.command(id, %{"on" => true, "brightness" => 0.5})
    assert_receive {:mqtt, "z2m/lamp/set", cmd_json}, 1_000
    assert JSON.decode!(cmd_json) == %{"state" => "ON", "brightness" => 128}

    MqttX.Client.unsubscribe(client, "z2m/lamp/set")
    assert {:error, :unavailable} = Home.command(id, %{"on" => false})

    :ok = MqttX.Client.publish(client, config_topic, "")
    assert_receive {:device_status_changed, %{device_id: ^id, status: :missing}}, 1_000
  end

  test "emits repeated button events and coexists with Itho on the shared broker" do
    {:ok, z2m} = connect(client_id: "z2m-btn-test")
    {:ok, itho} = connect(client_id: "itho-coexist-test")
    disconnect_on_exit(z2m)
    disconnect_on_exit(itho)

    Huismus.Itho.reset()

    :ok =
      MqttX.Client.publish(
        z2m,
        "homeassistant/event/btn_1/config",
        JSON.encode!(%{
          "state_topic" => "z2m/btn",
          "event_types" => ["single", "double"],
          "device" => %{"identifiers" => ["btn_1"], "name" => "Wall Button"}
        })
      )

    :ok =
      MqttX.Client.publish(
        itho,
        "itho/deviceinfo",
        ~s|{"itho_devtype":"CVE","add-on_hwid":"58:2A:BD:CO:EX:01"}|
      )

    assert_receive {:device_updated, _first_id}, 1_000
    assert_receive {:device_updated, _second_id}, 1_000
    %{id: btn_id} = Enum.find(Home.devices(), &(&1.uid == "btn_1"))

    :ok = MqttX.Client.publish(z2m, "z2m/btn", ~s|{"event_type":"single"}|)
    assert_receive {:state_changed, %{device_id: ^btn_id, key: "button", new: "press"}}, 1_000

    :ok = MqttX.Client.publish(z2m, "z2m/btn", ~s|{"event_type":"single"}|)
    assert_receive {:state_changed, %{device_id: ^btn_id, key: "button", new: "press"}}, 1_000

    assert Enum.any?(Home.devices(), &(&1.uid == "58:2A:BD:CO:EX:01"))
    assert Enum.any?(Home.devices(), &(&1.uid == "btn_1"))
  end

  test "discovers SlimmeLezer Mini P1 sensors with labels and records history series" do
    {:ok, client} = connect(client_id: "slimmelezer-test")
    disconnect_on_exit(client)

    dev = %{"identifiers" => ["slimmelezer_test"], "name" => "SlimmeLezer Mini"}

    sensors = [
      {"power_delivered", "Power Consumed", "power", "W", "sl/sensor/power_delivered/state"},
      {"power_returned", "Power Produced", "power", "W", "sl/sensor/power_returned/state"},
      {"energy_t1", "Energy Consumed T1", "energy", "kWh", "sl/sensor/energy_t1/state"},
      {"energy_t2", "Energy Consumed T2", "energy", "kWh", "sl/sensor/energy_t2/state"},
      {"gas", "Gas Consumed", "gas", "m³", "sl/sensor/gas/state"}
    ]

    for {obj, name, class, unit, topic} <- sensors do
      :ok =
        MqttX.Client.publish(
          client,
          "homeassistant/sensor/slimmelezer-mini/#{obj}/config",
          JSON.encode!(%{
            "name" => name,
            "device_class" => class,
            "unit_of_measurement" => unit,
            "state_topic" => topic,
            "device" => dev
          })
        )
    end

    assert_receive {:device_updated, id}, 1_000
    assert_receive {:availability_changed, %{device_id: ^id, available: true}}, 1_000

    :ok = MqttX.Client.publish(client, "sl/sensor/power_delivered/state", "420")
    :ok = MqttX.Client.publish(client, "sl/sensor/energy_t1/state", "100.5")
    :ok = MqttX.Client.publish(client, "sl/sensor/gas/state", "50.125")

    assert_receive {:state_changed, %{device_id: ^id, key: "power_power_delivered", new: 420.0}},
                   1_000

    assert_receive {:state_changed, %{device_id: ^id, key: "energy_energy_t1", new: 100.5}}, 1_000
    assert_receive {:state_changed, %{device_id: ^id, key: "gas", new: 50.125}}, 1_000

    meter = device("slimmelezer_test")
    caps = Map.new(meter.capabilities, &{&1.key, &1})
    assert HuismusWeb.Capability.label(caps["power_power_delivered"]) == "Power Consumed"
    assert HuismusWeb.Capability.label(caps["power_power_returned"]) == "Power Produced"
    assert HuismusWeb.Capability.label(caps["gas"]) == "Gas"

    assert HuismusWeb.Capability.capability_text(caps["power_power_delivered"], 420.0) ==
             "Power Consumed 420.0 W"

    assert HuismusWeb.Capability.capability_text(caps["gas"], 50.125) == "Gas 50.125 m³"

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    :ok = Huismus.History.record_sample(id, "power_power_delivered", 420.0, now)
    :ok = Huismus.History.record_sample(id, "energy_energy_t1", 100.5, DateTime.add(now, -3600))
    :ok = Huismus.History.record_sample(id, "energy_energy_t1", 101.25, now)
    :ok = Huismus.History.record_sample(id, "gas", 50.125, DateTime.add(now, -3600))
    :ok = Huismus.History.record_sample(id, "gas", 50.625, now)

    history = Huismus.History.for_device(meter, :day, now: now)
    assert history["power_power_delivered"].state_class == :measurement
    assert history["energy_energy_t1"].state_class == :total_increasing
    assert_in_delta history["energy_energy_t1"].total, 0.75, 0.001
    assert history["gas"].state_class == :total_increasing
    assert_in_delta history["gas"].total, 0.5, 0.001
  end
end
