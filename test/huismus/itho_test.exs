defmodule Huismus.IthoTest do
  # The broker listens on one fixed port, and Huismus.Itho and Huismus.Home
  # are shared.
  use Huismus.DataCase, async: false

  import Huismus.MqttCase

  alias Huismus.Home

  @deviceinfo ~s|{"itho_devtype":"CVE-Silent","add-on_hwid":"58:2A:BD:00:00:01"}|
  @status ~s|{"Temperature":21.4,"RelativeHumidity":48.2,"Speed status":30.5,"Ventilation setpoint (%)":30,"Fan speed (rpm)":1020,"Filter dirty":0,"CO2level (ppm)":"not available"}|

  setup do
    # The integration's state is shared; start each test as after a restart.
    Agent.update(Huismus.Itho, &%{&1 | uid: nil, online: nil, speed: nil})
    Home.disconnected("itho")
    Home.subscribe()
    Huismus.Itho.subscribe()
    on_exit(fn -> Home.remove_entry("itho") end)
  end

  defp itho, do: Enum.find(Home.devices(), &(&1.uid == "58:2A:BD:00:00:01"))

  defp values(device),
    do:
      for(
        %{key: key, state: %{value: value}} when value != nil <- device.capabilities,
        into: %{},
        do: {key, value}
      )

  test "announces the unit and reports what the add-on publishes" do
    {:ok, addon} = connect()
    disconnect_on_exit(addon)

    # As the add-on does on connecting: the set speed before what it is.
    :ok = MqttX.Client.publish(addon, "itho/state", "84")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", @deviceinfo)
    assert_receive {:device_updated, _id}
    %{id: id} = itho()
    assert_receive {:state_changed, %{device_id: ^id, key: "fan_speed", new: 0.3294}}

    :ok = MqttX.Client.publish(addon, "itho/ithostatus", @status)
    assert_receive {:state_changed, %{device_id: ^id, key: "temperature", new: 21.4}}

    assert %{name: "Itho CVE-Silent"} = device = itho()

    assert values(device) == %{
             "temperature" => 21.4,
             "humidity" => 0.482,
             "fan_speed" => 0.3294,
             "ventilation_setpoint" => 0.3,
             "fan_rpm" => 1020,
             "filter_dirty" => false
           }
  end

  test "a value the unit no longer has becomes unknown" do
    {:ok, addon} = connect()
    disconnect_on_exit(addon)
    # A unit of its own: Home keeps the values of the other tests' unit.
    uid = "58:2A:BD:00:00:02"
    deviceinfo = String.replace(@deviceinfo, "58:2A:BD:00:00:01", uid)
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", deviceinfo)
    :ok = MqttX.Client.publish(addon, "itho/ithostatus", @status)
    assert_receive {:state_changed, %{key: "humidity", new: 0.482}}

    gone =
      String.replace(@status, ~s|"RelativeHumidity":48.2|, ~s|"RelativeHumidity":"not available"|)

    :ok = MqttX.Client.publish(addon, "itho/ithostatus", gone)
    assert_receive {:state_changed, %{key: "humidity", old: 0.482, new: nil}}
    assert values(Enum.find(Home.devices(), &(&1.uid == uid)))["temperature"] == 21.4
  end

  test "survives a payload that is not text" do
    {:ok, addon} = connect()
    disconnect_on_exit(addon)

    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", <<255, 0>>)
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    assert_receive {:itho, %{online: true}}
  end

  test "marks the unit unavailable when the add-on's connection drops" do
    Process.flag(:trap_exit, true)
    {:ok, addon} = connect(will_topic: "itho/lwt", will_payload: "offline", will_retain: true)

    # In the add-on's order: online first, then what it is.
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", @deviceinfo)
    assert_receive {:availability_changed, %{device_id: id, available: true}}
    assert itho().available

    Process.exit(addon, :kill)
    assert_receive {:availability_changed, %{device_id: ^id, available: false}}, 1_000
    refute itho().available
  end

  test "marks the unit unavailable when the integration restarts, until it is back" do
    Process.flag(:trap_exit, true)
    {:ok, addon} = connect()
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", @deviceinfo)
    assert_receive {:availability_changed, %{device_id: id, available: true}}

    Process.exit(Process.whereis(Huismus.Itho), :kill)
    assert_receive {:availability_changed, %{device_id: ^id, available: false}}, 1_000
    MqttX.Client.disconnect(addon)

    # The add-on connects again once the broker is back, which this waits for.
    children = Supervisor.which_children(Huismus.Integration.Supervisor)
    {_id, itho, _type, _modules} = List.keyfind(children, Huismus.Itho, 0)
    Supervisor.which_children(itho)
    {:ok, addon} = connect()
    disconnect_on_exit(addon)
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", @deviceinfo)
    assert_receive {:availability_changed, %{device_id: ^id, available: true}}, 1_000
  end

  test "refuses a wrong password, a wrong username and no credentials" do
    Process.flag(:trap_exit, true)

    for credentials <- [[password: "wrong"], [username: "x"], [username: nil, password: nil]] do
      assert {:error, _reason} = connect(credentials)
    end
  end
end
