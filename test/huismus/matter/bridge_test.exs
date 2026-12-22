defmodule Huismus.Matter.BridgeTest do
  # The bridge has global names and shares MatterEx's commissioning state.
  use HuismusWeb.ConnCase, async: false

  import Huismus.MqttCase
  import Phoenix.LiveViewTest

  alias Huismus.Home
  alias Huismus.Matter.{Bridge, CASE, Commissioner, Device, Fabric, Interaction, SetupCode}
  alias Huismus.Matter.Bridge.Device, as: BridgeDevice

  # Each test has its own bridge, kept in its own directory.
  @moduletag :tmp_dir
  # A unit of its own, as Home keeps the states of the other tests' units.
  @deviceinfo ~s|{"itho_devtype":"CVE-Silent","add-on_hwid":"58:2A:BD:00:00:03"}|

  test "a controller finds the Itho behind the bridge's aggregator", %{tmp_dir: dir} do
    # No :mdns option, so it does not announce itself on the network.
    start_supervised!({Bridge, dir: dir, port: 0, tcp: false})
    {fabric, node_id} = pair(dir)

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

  test "shows its setup code on the page until a controller pairs", %{conn: conn} do
    # The page reads the bridge in the data dir, so this one is kept there.
    start_supervised!({Bridge, port: 0, tcp: false})
    {:ok, code} = Bridge.setup_code()
    <<a::binary-4, b::binary-3, c::binary-4>> = code
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.MatterLive)
    assert has_element?(view, "#bridge", "#{a}-#{b}-#{c}")

    {:ok, %{passcode: passcode}} = SetupCode.parse(code)

    {:ok, _device} =
      Commissioner.commission({127, 0, 0, 1}, Bridge.port(), passcode, Fabric.new())

    assert render(view) =~ "1 fabrics"
    refute has_element?(view, "#bridge", "#{a}-#{b}-#{c}")
  end

  test "announces itself on local networks, or on the interface named" do
    interfaces = [
      {~c"lo0", flags: [:up, :loopback, :running, :multicast], addr: {127, 0, 0, 1}},
      {~c"en0",
       flags: [:up, :broadcast, :running, :multicast],
       addr: {0xFE80, 0, 0, 0, 1, 2, 3, 4},
       addr: {10, 0, 0, 5}},
      {~c"utun0", flags: [:up, :pointtopoint, :running, :multicast], addr: {100, 64, 0, 2}},
      {~c"en1", flags: [:broadcast, :multicast], addr: {192, 168, 1, 9}},
      {~c"en2", flags: [:up, :broadcast, :running], addr: {192, 168, 2, 9}}
    ]

    assert Bridge.addresses(interfaces, nil) == [{10, 0, 0, 5}]
    assert Bridge.addresses(interfaces, "utun0") == [{100, 64, 0, 2}]
  end

  test "stays paired, with the same code and id, after a restart", %{tmp_dir: dir} do
    start_supervised!({Bridge, dir: dir, port: 0, tcp: false})
    {:ok, code} = Bridge.setup_code(dir)
    {fabric, node_id} = pair(dir)
    {:ok, channel} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    {:ok, _channel, values, _sub} = Interaction.subscribe(channel, Device.paths(), 1, 60)
    unique_id = Device.node_uid(values, nil)
    assert unique_id =~ ~r/^[0-9A-F]{32}$/

    stop_supervised!(Bridge)
    start_supervised!({Bridge, dir: dir, port: 0, tcp: false})

    assert Bridge.setup_code(dir) == {:ok, code}
    {:ok, channel} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    {:ok, _channel, values, _sub} = Interaction.subscribe(channel, Device.paths(), 1, 60)
    assert Device.node_uid(values, nil) == unique_id
  end

  test "the fan follows the Itho, and the Itho the fan", %{tmp_dir: dir} do
    Process.flag(:trap_exit, true)
    # The integration's state is shared; start without a speed.
    Agent.update(Huismus.Itho, &%{&1 | speed: nil})
    on_exit(fn -> Home.remove_entry("itho") end)
    start_supervised!({Bridge, dir: dir, port: 0, tcp: false})

    {:ok, addon} = connect(will_topic: "itho/lwt", will_payload: "offline", will_retain: true)
    {:ok, [0]} = MqttX.Client.subscribe(addon, "itho/cmd", qos: 0)
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", @deviceinfo)

    # Until the add-on sends the set speed, the speed the unit runs at.
    status(addon, 30)

    eventually(fn ->
      assert bridged(:reachable) == true
      assert bridged(:unique_id) == "58:2A:BD:00:00:03"
      assert bridged(:node_label) == "Itho CVE-Silent"
      assert fan() == %{fan_mode: 1, percent_setting: 30, percent_current: 30}
    end)

    :ok = MqttX.Client.publish(addon, "itho/state", "84")
    eventually(fn -> assert fan() == %{fan_mode: 1, percent_setting: 33, percent_current: 30} end)

    # A controller sets a speed: the mode follows, and the Itho gets it once.
    :ok = BridgeDevice.write_attribute(:itho, :fan_control, :percent_setting, 68)
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":173}|}
    eventually(fn -> assert fan() == %{fan_mode: 3, percent_setting: 68, percent_current: 68} end)
    refute_receive {:mqtt, "itho/cmd", _}, 200

    # Off, as a mode.
    :ok = BridgeDevice.write_attribute(:itho, :fan_control, :fan_mode, 0)
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":0}|}
    eventually(fn -> assert fan() == %{fan_mode: 0, percent_setting: 0, percent_current: 0} end)
    :ok = MqttX.Client.publish(addon, "itho/state", "0")

    # The Itho changes by itself; nothing goes back to it.
    :ok = MqttX.Client.publish(addon, "itho/state", "128")
    status(addon, 50)
    eventually(fn -> assert fan() == %{fan_mode: 2, percent_setting: 50, percent_current: 50} end)
    refute_receive {:mqtt, "itho/cmd", _}, 200

    # The add-on drops off: unreachable, and a write is undone.
    Process.exit(addon, :kill)
    eventually(fn -> assert bridged(:reachable) == false end)
    :ok = BridgeDevice.write_attribute(:itho, :fan_control, :percent_setting, 100)
    eventually(fn -> assert fan() == %{fan_mode: 2, percent_setting: 50, percent_current: 50} end)
  end

  test "a controller's speed survives other devices' reports", %{tmp_dir: dir} do
    Agent.update(Huismus.Itho, &%{&1 | speed: nil})
    on_exit(fn -> for entry <- ["itho", "test"], do: Home.remove_entry(entry) end)
    start_supervised!({Bridge, dir: dir, port: 0, tcp: false})

    deviceinfo = String.replace(@deviceinfo, "00:03", "00:04")
    capability = %{key: "temperature", kind: "temperature"}
    :ok = Home.announce("test", %{uid: "t1", name: "T1", capabilities: [capability]})

    {:ok, addon} = connect()
    disconnect_on_exit(addon)
    {:ok, [0]} = MqttX.Client.subscribe(addon, "itho/cmd", qos: 0)
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", deviceinfo)
    :ok = MqttX.Client.publish(addon, "itho/state", "51")
    eventually(fn -> assert fan().percent_setting == 20 end)

    # The write comes while the fan still has the report to look at.
    :sys.suspend(Bridge.Fan)
    :ok = Home.report("test", "t1", %{"temperature" => 20.1})
    :ok = BridgeDevice.write_attribute(:itho, :fan_control, :percent_setting, 80)
    :sys.resume(Bridge.Fan)
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":204}|}

    # The add-on has yet to say it set the speed.
    :ok = Home.report("test", "t1", %{"temperature" => 20.2})
    %{pending: {80, settle}} = :sys.get_state(Bridge.Fan)
    assert fan().percent_setting == 80

    # It never does, so the fan goes back to what the Itho does.
    send(Bridge.Fan, {:settle, settle})
    :sys.get_state(Bridge.Fan)
    assert fan().percent_setting == 20
  end

  defp status(addon, setpoint) do
    :ok =
      MqttX.Client.publish(addon, "itho/ithostatus", ~s|{"Ventilation setpoint (%)":#{setpoint}}|)
  end

  # Pairs with the code the bridge gives, as a controller would.
  defp pair(dir) do
    {:ok, code} = Bridge.setup_code(dir)
    {:ok, %{passcode: passcode}} = SetupCode.parse(code)
    fabric = Fabric.new()

    {:ok, %{node_id: node_id}} =
      Commissioner.commission({127, 0, 0, 1}, Bridge.port(), passcode, fabric)

    {fabric, node_id}
  end

  defp bridged(attribute) do
    {:ok, value} =
      BridgeDevice.read_attribute(:itho, :bridged_device_basic_information, attribute)

    value
  end

  defp fan do
    for attribute <- [:fan_mode, :percent_setting, :percent_current], into: %{} do
      {:ok, value} = BridgeDevice.read_attribute(:itho, :fan_control, attribute)
      {attribute, value}
    end
  end

  # The fan follows through PubSub and MatterEx's reporting, apart from the test.
  defp eventually(check, tries \\ 50) do
    check.()
  rescue
    error in ExUnit.AssertionError ->
      if tries == 1, do: reraise(error, __STACKTRACE__)
      Process.sleep(20)
      eventually(check, tries - 1)
  end
end
