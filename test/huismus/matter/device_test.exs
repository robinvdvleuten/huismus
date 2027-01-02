defmodule Huismus.Matter.DeviceTest do
  use ExUnit.Case, async: true

  alias Huismus.Matter.Device

  # As an Aqara Hub M3 reported them: a T1 sensor on endpoint 6 with its
  # measurements on 7 and 8, a smoke alarm on 4 and a curtain motor on 2.
  @values %{
    {0, 0x28, 3} => "Aqara Hub M3",
    {0, 0x1D, 3} => [1, 2, 4, 6, 7, 8],
    {1, 0x1D, 3} => [2, 4, 6, 7, 8],
    {2, 0x1D, 3} => [],
    {2, 0x39, 5} => "Aqara Roller Shade Driver E1",
    {2, 0x39, 0x12} => "lumi.00158d0000000001",
    {2, 0x39, 0x11} => true,
    {2, 0x2F, 12} => 84,
    {2, 0x0102, 14} => 9200,
    {4, 0x1D, 3} => [],
    {4, 0x39, 5} => "Aqara Smart Smoke Detector EU",
    {4, 0x2F, 12} => 112,
    {4, 0x5C, 0} => 0,
    {6, 0x1D, 3} => [7, 8],
    {6, 0x39, 5} => "Aqara Temp/Humidity Sensor T1",
    {6, 0x2F, 12} => 200,
    {7, 0x1D, 3} => [],
    {7, 0x0402, 0} => 1667,
    {8, 0x1D, 3} => [],
    {8, 0x0405, 0} => 7404
  }

  defp by_name(devices), do: Map.new(devices, &{&1.name, &1})

  test "makes a device of the hub and of each device behind it" do
    devices = by_name(Device.devices(@values, "node"))

    assert devices["Aqara Hub M3"] ==
             %{
               uid: "node",
               name: "Aqara Hub M3",
               via: nil,
               reachable: nil,
               capabilities: [],
               values: %{}
             }

    assert %{
             uid: "lumi.00158d0000000001",
             via: "node",
             reachable: true,
             capabilities: [%{key: "position", settable: false}, %{key: "battery"}],
             values: %{"position" => 0.08, "battery" => 0.42}
           } = devices["Aqara Roller Shade Driver E1"]

    assert %{uid: "node-4", values: %{"smoke" => false, "problem" => false, "battery" => 0.56}} =
             devices["Aqara Smart Smoke Detector EU"]

    # The measurements on its parts land on the T1 itself.
    assert %{
             capabilities: [%{key: "temperature"}, %{key: "humidity"}, %{key: "battery"}],
             values: %{"temperature" => 16.67, "humidity" => 0.7404, "battery" => 1.0}
           } = devices["Aqara Temp/Humidity Sensor T1"]
  end

  test "reports only what the latest report changed" do
    devices = by_name(Device.devices(@values, "node", [{8, 0x0405, 0}]))
    assert devices["Aqara Temp/Humidity Sensor T1"].values == %{"humidity" => 0.7404}
    assert devices["Aqara Roller Shade Driver E1"].values == %{}
  end

  test "leaves out a device the hub dropped, with the measurements on its parts" do
    # The T1 on 6, with its parts 7 and 8, is gone from the node's parts list.
    dropped = %{@values | {0, 0x1D, 3} => [1, 2, 4], {1, 0x1D, 3} => [2, 4]}
    devices = by_name(Device.devices(dropped, "node"))

    assert Map.keys(devices) ==
             ["Aqara Hub M3", "Aqara Roller Shade Driver E1", "Aqara Smart Smoke Detector EU"]

    assert devices["Aqara Hub M3"].capabilities == []
  end

  test "lets a shade be set only when it knows its position" do
    shade = "lumi.00158d0000000001"
    # FeatureMap: Lift and PositionAwareLift.
    positioned = Map.put(@values, {2, 0x0102, 0xFFFC}, 0b101)

    assert %{capabilities: [%{key: "position", settable: true} | _]} =
             by_name(Device.devices(positioned, "node"))["Aqara Roller Shade Driver E1"]

    # GoToLiftPercentage takes how far it is closed, in hundredths of a percent.
    assert Device.command(positioned, "node", shade, "position", 0.25) ==
             {:invoke, 2, 0x0102, 0x05, %{0 => {:uint, 7500}}}

    lift_only = Map.put(@values, {2, 0x0102, 0xFFFC}, 0b001)
    assert Device.command(lift_only, "node", shade, "position", 0.25) == {:error, :not_settable}

    assert Device.command(positioned, "node", "node-4", "position", 0.25) ==
             {:error, :not_settable}
  end

  test "maps light clusters (OnOff, LevelControl, ColorControl) and builds commands" do
    values = %{
      {0, 0x28, 3} => "Light Hub",
      {0, 0x1D, 3} => [1, 2],
      {1, 0x1D, 3} => [2],
      {2, 0x1D, 3} => [],
      {2, 0x39, 5} => "Ceiling Lamp",
      {2, 0x39, 0x12} => "lamp-1",
      {2, 0x39, 0x11} => true,
      {2, 0x0006, 0x0000} => true,
      {2, 0x0008, 0x0000} => 127,
      {2, 0x0300, 0x0007} => 250,
      {2, 0x0300, 0x400B} => 153,
      {2, 0x0300, 0x400C} => 500
    }

    lamp = by_name(Device.devices(values, "hub"))["Ceiling Lamp"]
    assert lamp.values == %{"on" => true, "brightness" => 0.5, "color_temperature" => 4000}

    assert [
             %{key: "on", kind: "on", settable: true},
             %{key: "brightness", kind: "brightness", settable: true},
             %{
               key: "color_temperature",
               kind: "color_temperature",
               settable: true,
               min: 2000,
               max: 6536
             }
           ] = lamp.capabilities

    assert Device.command(values, "hub", "lamp-1", "on", true) == {:invoke, 2, 0x0006, 0x01, nil}
    assert Device.command(values, "hub", "lamp-1", "on", false) == {:invoke, 2, 0x0006, 0x00, nil}

    assert Device.command(values, "hub", "lamp-1", "brightness", 0.5) ==
             {:invoke, 2, 0x0008, 0x04,
              %{0 => {:uint, 127}, 1 => {:uint, 0}, 2 => {:uint, 0}, 3 => {:uint, 0}}}

    # Clamps mireds to physical bounds [153, 500]
    assert Device.command(values, "hub", "lamp-1", "color_temperature", 10_000) ==
             {:invoke, 2, 0x0300, 0x0A,
              %{0 => {:uint, 153}, 1 => {:uint, 0}, 2 => {:uint, 0}, 3 => {:uint, 0}}}

    assert Device.command(values, "hub", "lamp-1", "color_temperature", 1000) ==
             {:invoke, 2, 0x0300, 0x0A,
              %{0 => {:uint, 500}, 1 => {:uint, 0}, 2 => {:uint, 0}, 3 => {:uint, 0}}}
  end

  test "maps occupancy, contact, water leak, illuminance, power, and energy" do
    values = %{
      {0, 0x28, 3} => "Sensor Hub",
      {0, 0x1D, 3} => [1, 2, 3, 4, 5],
      {1, 0x1D, 3} => [2, 3, 4, 5],
      {2, 0x39, 5} => "Door Sensor",
      {2, 0x1D, 0} => [%{0 => 0x0015, 1 => 1}],
      {2, 0x0045, 0x0000} => true,
      {2, 0x0406, 0x0000} => 0x01,
      {2, 0x0400, 0x0000} => 20_001,
      {3, 0x39, 5} => "Leak Sensor",
      {3, 0x1D, 0} => [%{0 => 0x0043, 1 => 1}],
      {3, 0x0045, 0x0000} => false,
      {4, 0x39, 5} => "Invalid Lux",
      {4, 0x0400, 0x0000} => 0xFFFF,
      {5, 0x39, 5} => "Power Plug",
      {5, 0x0090, 0x0008} => 12_540,
      {5, 0x0091, 0x0001} => %{0 => 1_250_000}
    }

    devices = by_name(Device.devices(values, "hub"))

    assert devices["Door Sensor"].values == %{
             "contact" => true,
             "occupancy" => true,
             "illuminance" => 100
           }

    assert devices["Leak Sensor"].values == %{"water_leak" => false}
    assert devices["Invalid Lux"].values == %{"illuminance" => nil}
    assert devices["Power Plug"].values == %{"power" => 12.5, "energy" => 1.25}
  end

  test "maps thermostat with bounds, mode values, write commands, and temperature dedup" do
    values = %{
      {0, 0x28, 3} => "Climate",
      {0, 0x1D, 3} => [1],
      {1, 0x0201, 0x0000} => 2100,
      {1, 0x0402, 0x0000} => 2050,
      {1, 0x0201, 0x0012} => 2150,
      {1, 0x0201, 0x0015} => 1000,
      {1, 0x0201, 0x0016} => 2800,
      {1, 0x0201, 0x001C} => 4,
      {1, 0x0201, 0xFFFC} => 0x21
    }

    [device] = Device.devices(values, "thermostat")
    # 0x0402 takes precedence over 0x0201 LocalTemperature, with only one capability.
    assert device.values == %{
             "temperature" => 20.5,
             "target_temperature" => 21.5,
             "thermostat_mode" => "heat"
           }

    assert Enum.count(device.capabilities, &(&1.key == "temperature")) == 1

    assert %{min: 10.0, max: 28.0, settable: true} =
             Enum.find(device.capabilities, &(&1.key == "target_temperature"))

    assert %{values: ["off", "heat", "auto"], settable: true} =
             Enum.find(device.capabilities, &(&1.key == "thermostat_mode"))

    assert Device.command(values, "thermostat", "thermostat", "target_temperature", 22.5) ==
             {:write, 1, 0x0201, 0x0012, {:int, 2250}}

    assert Device.command(values, "thermostat", "thermostat", "thermostat_mode", "off") ==
             {:write, 1, 0x0201, 0x001C, {:uint, 0}}

    assert Device.command(values, "thermostat", "thermostat", "thermostat_mode", "bogus") ==
             {:error, :not_settable}
  end

  test "maps switch button capability and events across feature modes" do
    base = %{
      {0, 0x28, 3} => "Switch Hub",
      {0, 0x1D, 3} => [1, 2, 3, 4],
      {1, 0x39, 5} => "LS Button",
      {1, 0x39, 0x12} => "btn-ls",
      {1, 0x003B, 0x0000} => 2,
      {1, 0x003B, 0xFFFC} => 0x01,
      {2, 0x39, 5} => "MS Button",
      {2, 0x39, 0x12} => "btn-ms",
      {2, 0x003B, 0xFFFC} => 0x02,
      {3, 0x39, 5} => "MSR Button",
      {3, 0x39, 0x12} => "btn-msr",
      {3, 0x003B, 0xFFFC} => 0x06,
      {4, 0x39, 5} => "Full Button",
      {4, 0x39, 0x12} => "btn-full",
      {4, 0x003B, 0xFFFC} => 0x1E
    }

    devices = by_name(Device.devices(base, "hub"))

    assert devices["MS Button"].capabilities == [
             %{key: "button", kind: "button", settable: false, values: ["press"]}
           ]

    assert devices["Full Button"].capabilities == [
             %{
               key: "button",
               kind: "button",
               settable: false,
               values: ["press", "double_press", "long_press", "release"]
             }
           ]

    raw_events = [
      %{endpoint: 1, cluster: 0x003B, event: 0x00, data: %{}},
      %{endpoint: 2, cluster: 0x003B, event: 0x01, data: %{}},
      %{endpoint: 3, cluster: 0x003B, event: 0x01, data: %{}},
      %{endpoint: 3, cluster: 0x003B, event: 0x03, data: %{}},
      %{endpoint: 4, cluster: 0x003B, event: 0x01, data: %{}},
      %{endpoint: 4, cluster: 0x003B, event: 0x03, data: %{}},
      %{endpoint: 4, cluster: 0x003B, event: 0x02, data: %{}},
      %{endpoint: 4, cluster: 0x003B, event: 0x04, data: %{}},
      %{endpoint: 4, cluster: 0x003B, event: 0x05, data: %{1 => 2}},
      %{endpoint: 4, cluster: 0x003B, event: 0x06, data: %{1 => 1}},
      %{endpoint: 4, cluster: 0x003B, event: 0x06, data: %{1 => 2}}
    ]

    assert Device.events(base, "hub", raw_events) == [
             {"btn-ls", %{"button" => "press"}},
             {"btn-ms", %{"button" => "press"}},
             {"btn-msr", %{"button" => "press"}},
             {"btn-full", %{"button" => "long_press"}},
             {"btn-full", %{"button" => "release"}},
             {"btn-full", %{"button" => "press"}},
             {"btn-full", %{"button" => "double_press"}}
           ]
  end

  test "scopes subscribe_paths and event_paths by ServerList" do
    static = %{{1, 0x001D, 0x0001} => [0x0006, 0x003B, 0x0402]}
    paths = Device.subscribe_paths(static)

    assert %{cluster: 0x001D, attribute: 0x0003} in paths
    assert %{cluster: 0x0039, attribute: 0x0011} in paths
    assert %{cluster: 0x0006, attribute: 0x0000} in paths
    assert %{cluster: 0x0402, attribute: 0x0000} in paths
    refute %{cluster: 0x0405, attribute: 0x0000} in paths

    assert Device.event_paths(static) == [%{cluster: 0x003B, is_urgent: true}]
    assert Device.event_paths(%{{1, 0x001D, 0x0001} => [0x0006]}) == []
    assert Device.event_paths(%{}) == []
    assert Device.subscribe_paths(%{}) == Device.subscribe_paths()
  end

  test "names the node by its own unique id when it has one" do
    assert Device.node_uid(%{{0, 0x28, 0x12} => "m3-1"}, "node") == "m3-1"
    assert Device.node_uid(%{}, "node") == "node"
  end

  test "separates static descriptor paths from dynamic subscription paths" do
    static = Device.static_paths()
    dynamic = Device.subscribe_paths()

    assert MapSet.disjoint?(MapSet.new(static), MapSet.new(dynamic))
    assert MapSet.new(static ++ dynamic) == MapSet.new(Device.paths())

    assert %{cluster: 0x0028, attribute: 0x0003} in static
    assert %{cluster: 0x0039, attribute: 0x0005} in static
    assert %{cluster: 0x0102, attribute: 0xFFFC} in static

    assert %{cluster: 0x001D, attribute: 0x0003} in dynamic
    assert %{cluster: 0x0039, attribute: 0x0011} in dynamic
    assert %{cluster: 0x0405, attribute: 0x0000} in dynamic
  end
end
