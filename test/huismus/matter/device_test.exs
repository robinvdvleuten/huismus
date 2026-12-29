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
             {2, 0x0102, 0x05, %{0 => {:uint, 7500}}}

    lift_only = Map.put(@values, {2, 0x0102, 0xFFFC}, 0b001)
    assert Device.command(lift_only, "node", shade, "position", 0.25) == {:error, :not_settable}

    assert Device.command(positioned, "node", "node-4", "position", 0.25) ==
             {:error, :not_settable}
  end

  test "names the node by its own unique id when it has one" do
    assert Device.node_uid(%{{0, 0x28, 0x12} => "m3-1"}, "node") == "m3-1"
    assert Device.node_uid(%{}, "node") == "node"
  end

  test "separates static descriptor paths from dynamic subscription paths" do
    static = Device.static_paths()
    dynamic = Device.subscribe_paths()

    assert %{cluster: 0x0028, attribute: 0x0003} in static
    assert %{cluster: 0x0039, attribute: 0x0005} in static
    assert %{cluster: 0x0102, attribute: 0xFFFC} in static
    refute %{cluster: 0x0028, attribute: 0x0003} in dynamic
    refute %{cluster: 0x0039, attribute: 0x0005} in dynamic
    refute %{cluster: 0x0102, attribute: 0xFFFC} in dynamic

    assert %{cluster: 0x001D, attribute: 0x0003} in dynamic
    assert %{cluster: 0x0039, attribute: 0x0011} in dynamic
    assert %{cluster: 0x0405, attribute: 0x0000} in dynamic
    assert length(dynamic) == 7
  end
end
