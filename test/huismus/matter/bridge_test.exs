defmodule Huismus.Matter.BridgeTest do
  # The bridge has global names and shares MatterEx's commissioning state.
  use HuismusWeb.ConnCase, async: false

  import Huismus.MqttCase
  import Phoenix.LiveViewTest

  alias Huismus.{Home, Mqtt}

  alias Huismus.Matter.{
    Bridge,
    CASE,
    Commissioner,
    Device,
    Fabric,
    Interaction,
    Session,
    SetupCode
  }

  alias Huismus.Matter.Bridge.Device, as: BridgeDevice

  # A unit of its own, as Home keeps the states of the other tests' units.
  @deviceinfo ~s|{"itho_devtype":"CVE-Silent","add-on_hwid":"58:2A:BD:00:00:03"}|

  setup do
    Mqtt.reset()

    on_exit(fn ->
      for entry <- ["itho", "mqtt", "matter", "test"], do: Home.remove_entry(entry)
    end)

    :ok
  end

  test "a controller finds the Itho behind the bridge's aggregator" do
    # No :mdns option, so it does not announce itself on the network.
    start_supervised!({Bridge, port: 0, tcp: false})

    Huismus.Itho.reset()
    {:ok, addon} = connect(client_id: "itho-bridge-agg")
    disconnect_on_exit(addon)
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", @deviceinfo)

    eventually(fn ->
      itho = Enum.find(Home.devices(), &(&1.uid == "58:2A:BD:00:00:03"))
      assert itho != nil
      assert Bridge.Sync.endpoint_for(itho.id) != nil
    end)

    itho = Enum.find(Home.devices(), &(&1.uid == "58:2A:BD:00:00:03"))
    ep = Bridge.Sync.endpoint_for(itho.id)

    {fabric, node_id} = pair()
    {:ok, session} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    paths = [%{cluster: 0x001D, attribute: 0} | Device.paths()]
    {:ok, values, _sub} = Interaction.subscribe(session, paths, 1, 60)
    Session.close(session)

    assert values[{0, 0x001D, 3}] == [1, ep]
    assert values[{1, 0x001D, 3}] == [ep]
    # Aggregator, then the fan that is also a bridged node.
    assert [%{0 => 0x000E}] = values[{1, 0x001D, 0}]
    assert [%{0 => 0x002B}, %{0 => 0x0013}] = values[{ep, 0x001D, 0}]

    assert [%{via: bridge}, %{uid: bridge, via: nil}] = Device.devices(values, "bridge")
  end

  test "shows its setup code on the page until a controller pairs", %{conn: conn} do
    start_supervised!({Bridge, port: 0, tcp: false})
    {:ok, code} = Bridge.setup_code()
    <<a::binary-4, b::binary-3, c::binary-4>> = code
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.MatterLive)
    assert has_element?(view, "#bridge", "#{a}-#{b}-#{c}")

    {:ok, %{passcode: passcode}} = SetupCode.parse(code)

    {:ok, _device} =
      Commissioner.commission({127, 0, 0, 1}, Bridge.port(), passcode, Fabric.new())

    assert render(view) =~ "Huismus is in Apple Home or another Matter app."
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

  test "stays paired, with the same code and id, after a restart" do
    start_supervised!({Bridge, port: 0, tcp: false})
    {:ok, code} = Bridge.setup_code()
    {fabric, node_id} = pair()
    {:ok, session} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    {:ok, values, _sub} = Interaction.subscribe(session, Device.paths(), 1, 60)
    Session.close(session)
    unique_id = Device.node_uid(values, nil)
    assert unique_id =~ ~r/^[0-9A-F]{32}$/

    stop_supervised!(Bridge)
    start_supervised!({Bridge, port: 0, tcp: false})

    assert Bridge.setup_code() == {:ok, code}
    {:ok, session} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    {:ok, values, _sub} = Interaction.subscribe(session, Device.paths(), 1, 60)
    Session.close(session)
    assert Device.node_uid(values, nil) == unique_id
  end

  test "the fan follows the Itho, and the Itho the fan" do
    Process.flag(:trap_exit, true)
    Huismus.Itho.reset()
    start_supervised!({Bridge, port: 0, tcp: false})

    {:ok, addon} = connect(will_topic: "itho/lwt", will_payload: "offline", will_retain: true)
    {:ok, [0]} = MqttX.Client.subscribe(addon, "itho/cmd", qos: 0)
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", @deviceinfo)

    status(addon, 30)

    ep =
      eventually(fn ->
        itho = Enum.find(Home.devices(), &(&1.uid == "58:2A:BD:00:00:03"))
        assert itho != nil
        ep = Bridge.Sync.endpoint_for(itho.id)
        assert ep != nil
        assert bridged(ep, :reachable) == true
        assert bridged(ep, :unique_id) == "58:2A:BD:00:00:03"
        assert bridged(ep, :node_label) == "Itho CVE-Silent"
        assert fan(ep) == %{fan_mode: 1, percent_setting: 30, percent_current: 30}
        ep
      end)

    :ok = MqttX.Client.publish(addon, "itho/state", "84")

    eventually(fn ->
      assert fan(ep) == %{fan_mode: 1, percent_setting: 33, percent_current: 30}
    end)

    # A controller sets a speed: the mode follows, and the Itho gets it once.
    :ok = BridgeDevice.write_attribute(ep, :fan_control, :percent_setting, 68)
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":173}|}

    eventually(fn ->
      assert fan(ep) == %{fan_mode: 3, percent_setting: 68, percent_current: 68}
    end)

    refute_receive {:mqtt, "itho/cmd", _}, 200

    # Off, as a mode.
    :ok = BridgeDevice.write_attribute(ep, :fan_control, :fan_mode, 0)
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":0}|}
    eventually(fn -> assert fan(ep) == %{fan_mode: 0, percent_setting: 0, percent_current: 0} end)
    :ok = MqttX.Client.publish(addon, "itho/state", "0")

    # The Itho changes by itself; nothing goes back to it.
    :ok = MqttX.Client.publish(addon, "itho/state", "128")
    status(addon, 50)

    eventually(fn ->
      assert fan(ep) == %{fan_mode: 2, percent_setting: 50, percent_current: 50}
    end)

    refute_receive {:mqtt, "itho/cmd", _}, 200

    # The add-on drops off: unreachable, and a write is undone.
    Process.exit(addon, :kill)
    eventually(fn -> assert bridged(ep, :reachable) == false end)
    :ok = BridgeDevice.write_attribute(ep, :fan_control, :percent_setting, 100)

    eventually(fn ->
      assert fan(ep) == %{fan_mode: 2, percent_setting: 50, percent_current: 50}
    end)
  end

  test "a controller's speed survives other devices' reports" do
    Huismus.Itho.reset()
    start_supervised!({Bridge, port: 0, tcp: false})

    deviceinfo = String.replace(@deviceinfo, "00:03", "00:04")
    capability = %{key: "temperature", kind: "temperature"}
    :ok = Home.announce("test", %{uid: "t1", name: "T1", capabilities: [capability]})

    {:ok, addon} = connect()
    disconnect_on_exit(addon)
    {:ok, [0]} = MqttX.Client.subscribe(addon, "itho/cmd", qos: 0)
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", deviceinfo)
    :ok = MqttX.Client.publish(addon, "itho/state", "51")

    {itho_id, ep} =
      eventually(fn ->
        itho = Enum.find(Home.devices(), &(&1.uid == "58:2A:BD:00:00:04"))
        assert itho != nil
        ep = Bridge.Sync.endpoint_for(itho.id)
        assert ep != nil
        assert fan(ep).percent_setting == 20
        {itho.id, ep}
      end)

    # The write comes while Sync still has the report to look at.
    :sys.suspend(Bridge.Sync)
    :ok = Home.report("test", "t1", %{"temperature" => 20.1})
    :ok = BridgeDevice.write_attribute(ep, :fan_control, :percent_setting, 80)
    :sys.resume(Bridge.Sync)
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":204}|}

    # The add-on has yet to say it set the speed.
    :ok = Home.report("test", "t1", %{"temperature" => 20.2})

    %{entries: %{^itho_id => %{pending: %{0x0202 => {_cmd, settle}}}}} =
      :sys.get_state(Bridge.Sync)

    assert fan(ep).percent_setting == 80

    # It never does, so the fan goes back to what the Itho does.
    send(Bridge.Sync, {:settle, itho_id, 0x0202, settle})
    _ = :sys.get_state(Bridge.Sync)
    assert fan(ep).percent_setting == 20
  end

  test "bridges MQTT light, cover, thermostat, and sensors over CASE and skips matter devices" do
    start_supervised!({Bridge, port: 0, tcp: false})
    {:ok, client} = connect(client_id: "mqtt-bridge-e2e")
    disconnect_on_exit(client)

    for topic <- ["z2m/lamp/set", "z2m/cover/set", "z2m/trv/temp/set", "z2m/trv/mode/set"],
        do: {:ok, [0]} = MqttX.Client.subscribe(client, topic, qos: 0)

    # Matter devices MUST never be re-bridged.
    :ok =
      Home.announce("matter", %{
        uid: "m-lamp",
        name: "Matter Lamp",
        capabilities: [%{key: "on", kind: "on"}]
      })

    # Publish MQTT discovery configs for a light, cover, thermostat, and contact/temp sensor.
    configs = [
      {"homeassistant/light/bridge_lamp/config",
       %{
         "schema" => "json",
         "state_topic" => "z2m/lamp",
         "command_topic" => "z2m/lamp/set",
         "brightness" => true,
         "brightness_scale" => 254,
         "supported_color_modes" => ["color_temp"],
         "min_mireds" => 153,
         "max_mireds" => 500,
         "device" => %{"identifiers" => ["bridge_lamp"], "name" => "Living Lamp"}
       }},
      {"homeassistant/cover/bridge_cover/config",
       %{
         "position_topic" => "z2m/cover",
         "set_position_topic" => "z2m/cover/set",
         "device" => %{"identifiers" => ["bridge_cover"], "name" => "Living Cover"}
       }},
      {"homeassistant/climate/bridge_trv/config",
       %{
         "current_temperature_topic" => "z2m/trv/cur",
         "temperature_state_topic" => "z2m/trv/temp",
         "temperature_command_topic" => "z2m/trv/temp/set",
         "mode_state_topic" => "z2m/trv/mode",
         "mode_command_topic" => "z2m/trv/mode/set",
         "modes" => ["off", "heat", "auto"],
         "device" => %{"identifiers" => ["bridge_trv"], "name" => "Study TRV"}
       }},
      {"homeassistant/binary_sensor/bridge_door/config",
       %{
         "device_class" => "door",
         "state_topic" => "z2m/door",
         "device" => %{"identifiers" => ["bridge_door"], "name" => "Front Door"}
       }},
      {"homeassistant/sensor/bridge_door_temp/config",
       %{
         "device_class" => "temperature",
         "unit_of_measurement" => "°C",
         "state_topic" => "z2m/door/temp",
         "device" => %{"identifiers" => ["bridge_door"], "name" => "Front Door"}
       }}
    ]

    for {topic, cfg} <- configs,
        do: :ok = MqttX.Client.publish(client, topic, JSON.encode!(cfg))

    eps =
      eventually(fn ->
        by_uid = Map.new(Home.devices(), &{&1.uid, &1.id})
        assert is_nil(Bridge.Sync.endpoint_for(by_uid["m-lamp"]))

        eps =
          for uid <- ["bridge_lamp", "bridge_cover", "bridge_trv", "bridge_door"], into: %{} do
            ep = Bridge.Sync.endpoint_for(by_uid[uid])
            assert ep != nil
            {uid, ep}
          end

        eps
      end)

    :ok =
      MqttX.Client.publish(
        client,
        "z2m/lamp",
        ~s|{"state":"OFF","brightness":127,"color_temp":250}|
      )

    :ok = MqttX.Client.publish(client, "z2m/cover", "25")
    :ok = MqttX.Client.publish(client, "z2m/trv/cur", "19.5")
    :ok = MqttX.Client.publish(client, "z2m/trv/temp", "20.5")
    :ok = MqttX.Client.publish(client, "z2m/trv/mode", "heat")
    :ok = MqttX.Client.publish(client, "z2m/door", "ON")
    :ok = MqttX.Client.publish(client, "z2m/door/temp", "18.2")

    eventually(fn ->
      assert BridgeDevice.read_attribute(eps["bridge_lamp"], :level_control, :current_level) ==
               {:ok, 127}

      assert BridgeDevice.read_attribute(eps["bridge_lamp"], :color_control, :color_temperature) ==
               {:ok, 250}

      assert BridgeDevice.read_attribute(
               eps["bridge_cover"],
               :window_covering,
               :current_position_lift_percent_100ths
             ) == {:ok, 7500}

      assert BridgeDevice.read_attribute(eps["bridge_trv"], :thermostat, :local_temperature) ==
               {:ok, 1950}

      assert BridgeDevice.read_attribute(
               eps["bridge_trv"],
               :thermostat,
               :occupied_heating_setpoint
             ) == {:ok, 2050}

      assert BridgeDevice.read_attribute(eps["bridge_trv"], :thermostat, :system_mode) == {:ok, 4}

      assert BridgeDevice.read_attribute(eps["bridge_door"], :boolean_state, :state_value) ==
               {:ok, false}

      assert BridgeDevice.read_attribute(
               eps["bridge_door"],
               :temperature_measurement,
               :measured_value
             ) == {:ok, 1820}
    end)

    # Real Matter controller CASE session reads all bridged devices through Huismus's own parser.
    {fabric, node_id} = pair()
    {:ok, session} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    {:ok, values, _sub} = Interaction.subscribe(session, Device.paths(), 1, 60)

    discovered = Map.new(Device.devices(values, "bridge"), &{&1.uid, &1})
    refute Map.has_key?(discovered, "m-lamp")

    assert discovered["bridge_lamp"].values == %{
             "on" => false,
             "brightness" => 0.5,
             "color_temperature" => 4000
           }

    assert discovered["bridge_cover"].values == %{"position" => 0.25}

    assert discovered["bridge_trv"].values == %{
             "temperature" => 19.5,
             "target_temperature" => 20.5,
             "thermostat_mode" => "heat"
           }

    assert discovered["bridge_door"].values == %{"contact" => false, "temperature" => 18.2}

    # Invoke OnOff.On on the bridged light over CASE -> MQTT command.
    assert {:ok, _} = Interaction.invoke(session, eps["bridge_lamp"], 0x0006, 0x01)
    assert_receive {:mqtt, "z2m/lamp/set", cmd_json}, 1_000
    assert JSON.decode!(cmd_json) == %{"state" => "ON"}

    # Invoke WindowCovering.GoToLiftPercentage over CASE -> MQTT command.
    assert {:ok, _} =
             Interaction.invoke(session, eps["bridge_cover"], 0x0102, 0x05, %{0 => {:uint, 2500}})

    assert_receive {:mqtt, "z2m/cover/set", "75"}, 1_000

    # WriteRequest Thermostat setpoint over CASE -> MQTT command.
    assert :ok = Interaction.write(session, eps["bridge_trv"], 0x0201, 0x0012, {:int, 2200})
    assert_receive {:mqtt, "z2m/trv/temp/set", "22"}, 1_000

    # Removing a device from Home removes its bridged endpoint from PartsList.
    Home.remove_device("mqtt", "bridge_cover")
    eventually(fn -> refute eps["bridge_cover"] in BridgeDevice.dynamic_endpoints() end)

    Session.close(session)
  end

  test "bridges MQTT smoke and water leak alarms over CASE with live trigger and clear" do
    start_supervised!({Bridge, port: 0, tcp: false})
    {:ok, client} = connect(client_id: "mqtt-alarm-bridge-e2e")
    disconnect_on_exit(client)

    configs = [
      {"homeassistant/binary_sensor/hall_smoke/config",
       %{
         "device_class" => "smoke",
         "state_topic" => "z2m/smoke",
         "device" => %{"identifiers" => ["hall_smoke"], "name" => "Hall Smoke"}
       }},
      {"homeassistant/binary_sensor/hall_smoke_problem/config",
       %{
         "device_class" => "problem",
         "state_topic" => "z2m/smoke_problem",
         "device" => %{"identifiers" => ["hall_smoke"], "name" => "Hall Smoke"}
       }},
      {"homeassistant/binary_sensor/sink_leak/config",
       %{
         "device_class" => "moisture",
         "state_topic" => "z2m/leak",
         "device" => %{"identifiers" => ["sink_leak"], "name" => "Sink Leak"}
       }}
    ]

    for {topic, cfg} <- configs,
        do: :ok = MqttX.Client.publish(client, topic, JSON.encode!(cfg))

    eps =
      eventually(fn ->
        by_uid = Map.new(Home.devices(), &{&1.uid, &1.id})
        smoke_ep = Bridge.Sync.endpoint_for(by_uid["hall_smoke"])
        leak_ep = Bridge.Sync.endpoint_for(by_uid["sink_leak"])
        assert smoke_ep != nil
        assert leak_ep != nil
        %{"smoke" => smoke_ep, "leak" => leak_ep}
      end)

    # Trigger smoke and water leak alarms.
    :ok = MqttX.Client.publish(client, "z2m/smoke", "ON")
    :ok = MqttX.Client.publish(client, "z2m/smoke_problem", "OFF")
    :ok = MqttX.Client.publish(client, "z2m/leak", "ON")

    eventually(fn ->
      assert BridgeDevice.read_attribute(eps["smoke"], :smoke_co_alarm, :expressed_state) ==
               {:ok, 1}

      assert BridgeDevice.read_attribute(eps["leak"], :boolean_state, :state_value) == {:ok, true}
    end)

    {fabric, node_id} = pair()
    {:ok, session} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    {:ok, values, _sub} = Interaction.subscribe(session, Device.paths(), 1, 60)

    assert [%{0 => 0x0043}, %{0 => 0x0013}] = values[{eps["leak"], 0x001D, 0}]
    discovered = Map.new(Device.devices(values, "bridge"), &{&1.uid, &1})
    assert discovered["hall_smoke"].values == %{"smoke" => true, "problem" => false}
    assert discovered["sink_leak"].values == %{"water_leak" => true}

    # Clear both alarms and verify problem state surfaces on SmokeCOAlarm.
    :ok = MqttX.Client.publish(client, "z2m/smoke", "OFF")
    :ok = MqttX.Client.publish(client, "z2m/smoke_problem", "ON")
    :ok = MqttX.Client.publish(client, "z2m/leak", "OFF")

    eventually(fn ->
      assert BridgeDevice.read_attribute(eps["smoke"], :smoke_co_alarm, :expressed_state) ==
               {:ok, 5}

      assert BridgeDevice.read_attribute(eps["leak"], :boolean_state, :state_value) ==
               {:ok, false}
    end)

    {:ok, cleared_values, _sub2} = Interaction.subscribe(session, Device.paths(), 1, 60)
    cleared = Map.new(Device.devices(cleared_values, "bridge"), &{&1.uid, &1})
    assert cleared["hall_smoke"].values == %{"smoke" => false, "problem" => true}
    assert cleared["sink_leak"].values == %{"water_leak" => false}

    Session.close(session)
  end

  test "removes dynamic endpoints without crashing Bridge.Node during active subscriptions" do
    start_supervised!({Bridge, port: 0})
    {fabric, node_id} = pair()
    {:ok, session} = CASE.establish({127, 0, 0, 1}, Bridge.port(), fabric, node_id)
    {:ok, _values, _sub} = Interaction.subscribe(session, Device.paths(), 1, 60)

    node_pid = Process.whereis(Huismus.Matter.Bridge.Node)
    assert is_pid(node_pid)

    stop_spam = Task.async(fn -> spam_attr_changes(node_pid, 200) end)

    for i <- 1..15 do
      ep = 50 + i

      :ok =
        BridgeDevice.add_endpoint(
          ep,
          [%{0 => {:uint, 0x0100}, 1 => {:uint, 1}}],
          [MatterEx.Cluster.OnOff],
          %{}
        )

      send(node_pid, {:attribute_changed, ep, 0x0006})
      :ok = BridgeDevice.remove_endpoint(ep)
      refute ep in BridgeDevice.dynamic_endpoints()
    end

    Task.await(stop_spam, 5_000)
    assert Process.whereis(Huismus.Matter.Bridge.Node) == node_pid
    Session.close(session)
  end

  defp spam_attr_changes(_node_pid, 0), do: :ok

  defp spam_attr_changes(node_pid, remaining) do
    send(node_pid, {:attribute_changed, 51, 0x0006})
    spam_attr_changes(node_pid, remaining - 1)
  end

  defp status(addon, setpoint) do
    :ok =
      MqttX.Client.publish(addon, "itho/ithostatus", ~s|{"Ventilation setpoint (%)":#{setpoint}}|)
  end

  defp pair() do
    {:ok, code} = Bridge.setup_code()
    {:ok, %{passcode: passcode}} = SetupCode.parse(code)
    fabric = Fabric.new()

    {:ok, %{node_id: node_id}} =
      Commissioner.commission({127, 0, 0, 1}, Bridge.port(), passcode, fabric)

    {fabric, node_id}
  end

  defp bridged(ep, attribute) do
    {:ok, value} =
      BridgeDevice.read_attribute(ep, :bridged_device_basic_information, attribute)

    value
  end

  defp fan(ep) do
    for attribute <- [:fan_mode, :percent_setting, :percent_current], into: %{} do
      {:ok, value} = BridgeDevice.read_attribute(ep, :fan_control, attribute)
      {attribute, value}
    end
  end

  defp eventually(check, tries \\ 50) do
    check.()
  rescue
    error in ExUnit.AssertionError ->
      if tries == 1, do: reraise(error, __STACKTRACE__)
      Process.sleep(20)
      eventually(check, tries - 1)
  end
end
