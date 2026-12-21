defmodule Huismus.Matter.BridgeTest do
  # The bridge has global names and shares MatterEx's commissioning state.
  use ExUnit.Case, async: false

  alias Huismus.Matter.{Bridge, CASE, Commissioner, Device, Fabric, Interaction}

  @passcode 20_202_021

  test "a controller finds the Itho behind the bridge's aggregator" do
    # No :mdns option, so it does not announce itself on the network.
    start_supervised!({Bridge, passcode: @passcode, port: 0, tcp: false})
    fabric = Fabric.new()

    {:ok, %{node_id: node_id}} =
      Commissioner.commission({127, 0, 0, 1}, Bridge.port(), @passcode, fabric)

    {:ok, channel} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    # Huismus reads no device types, so the test asks for them too.
    paths = [%{cluster: 0x001D, attribute: 0} | Device.paths()]
    {:ok, _channel, values, _sub} = Interaction.subscribe(channel, paths, 1, 60)

    assert values[{0, 0x001D, 3}] == [1, 2]
    assert values[{1, 0x001D, 3}] == [2]
    # Aggregator, then the fan that is also a bridged node.
    assert [%{0 => 0x000E}] = values[{1, 0x001D, 0}]
    assert [%{0 => 0x002B}, %{0 => 0x0013}] = values[{2, 0x001D, 0}]

    assert [%{via: bridge}, %{uid: bridge, via: nil}] = Device.devices(values, "bridge")
  end
end
