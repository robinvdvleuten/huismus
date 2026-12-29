defmodule Huismus.MatterTest do
  # The fake sensor, the fake responder and Huismus.Matter share test state.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Home
  alias Huismus.Matter
  alias Huismus.Matter.{FakeMDNS, FakeSensor, Sensors}

  @passcode 20_202_021

  setup do
    # Leaves the shared controller as it found it, should a test fail halfway.
    on_exit(fn ->
      for %{node_id: node_id} <- Matter.nodes(), do: Matter.forget(node_id)
    end)
  end

  test "pairs from the page, follows the humidity and unpairs", %{conn: conn} do
    FakeSensor.serve(@passcode) |> FakeMDNS.serve()
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)
    Home.subscribe()
    {:ok, matter, _html} = live_isolated(conn, HuismusWeb.MatterLive)
    {:ok, view, _html} = live(conn, ~p"/")

    matter |> form("#pair-form", setup_code: code) |> render_submit()
    assert render_async(matter, 10_000) =~ "Paired."
    assert has_element?(matter, "#matter-nodes")
    assert [%{node_id: node_id}] = Matter.nodes()

    # A sensor outside a bridge: its measurements belong to the node.
    assert_receive {:state_changed, %{key: "humidity", new: 0.5, device_id: id}}, 5_000
    assert has_element?(view, "##{id}-humidity", "50.0 %")

    FakeSensor.update_attribute(1, :relative_humidity_measurement, :measured_value, 6180)
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", new: 0.618}}, 5_000
    assert has_element?(view, "##{id}-humidity", "61.8 %")

    # After a restart only the database is left, and it is enough.
    flush()
    :ok = Supervisor.terminate_child(Huismus.Integration.Supervisor, {Matter, "matter"})
    {:ok, _pid} = Supervisor.restart_child(Huismus.Integration.Supervisor, {Matter, "matter"})
    assert_receive {:device_updated, ^id}, 5_000
    assert [%{id: ^id}] = Home.devices()

    FakeSensor.update_attribute(1, :relative_humidity_measurement, :measured_value, 4250)
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", new: 0.425}}, 5_000

    matter |> element("#unpair-#{node_id}") |> render_click()
    assert render_async(matter, 10_000) =~ "Unpaired."
    assert Matter.nodes() == []
    assert Home.devices() == []

    # The device dropped Huismus's fabric.
    assert FakeSensor.read_attribute(0, :operational_credentials, :commissioned_fabrics) ==
             {:ok, 0}
  end

  test "moves a shade over the subscription's session" do
    port = FakeSensor.serve(@passcode)
    FakeMDNS.serve(port)
    # Lift and PositionAwareLift, so it takes GoToLiftPercentage.
    FakeSensor.update_attribute(2, :window_covering, :feature_map, 0b101)
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)
    Home.subscribe()

    :ok = Matter.pair(code)
    assert_receive {:device_updated, id}, 5_000
    assert %{capabilities: capabilities} = Enum.find(Home.devices(), &(&1.id == id))
    assert %{kind: %{settable: true}} = Enum.find(capabilities, &(&1.key == "position"))

    assert Home.command(id, %{"position" => 0.25}) == :ok

    assert FakeSensor.read_attribute(2, :window_covering, :current_position_lift_percent_100ths) ==
             {:ok, 7500}

    assert_receive {:state_changed, %{device_id: ^id, key: "position", new: 0.25}}, 5_000

    # A report that comes in while a command waits for its answer still
    # lands. The device handles one message at a time, so a change made just
    # before the command goes out first, once the subscription's minimum
    # interval of a second since the last report has passed.
    Process.sleep(1_100)
    FakeSensor.update_attribute(1, :relative_humidity_measurement, :measured_value, 6180)
    assert Home.command(id, %{"position" => 0.5}) == :ok
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", new: 0.618}}, 5_000
    assert_receive {:state_changed, %{device_id: ^id, key: "position", new: 0.5}}, 5_000
  end

  test "connects again when the device goes quiet" do
    FakeSensor.serve(@passcode) |> FakeMDNS.serve()
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)
    Home.subscribe()

    :ok = Matter.pair(code)
    assert_receive {:device_updated, id}, 5_000
    [%{node_id: node_id}] = Matter.nodes()
    sensors = Sensors.whereis("matter", node_id)

    # As if the device let more than the subscription's max interval pass.
    # get_state waits for the first connect, which sets the timer.
    %{quiet_timer: {quiet, _timer}} = :sys.get_state(sensors)
    send(sensors, {:quiet, quiet})

    assert_receive {:availability_changed, %{device_id: ^id, available: false}}, 5_000
    assert_receive {:availability_changed, %{device_id: ^id, available: true}}, 5_000

    # The new subscription reports.
    FakeSensor.update_attribute(1, :relative_humidity_measurement, :measured_value, 3330)
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", new: 0.333}}, 5_000
  end

  test "shows the device again, with its id, after the core restarts" do
    FakeSensor.serve(@passcode) |> FakeMDNS.serve()
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)
    Home.subscribe()

    :ok = Matter.pair(code)
    assert_receive {:availability_changed, %{device_id: id, available: true}}, 5_000
    flush()

    # The core keeps only its device ids, as after a restart of Huismus.
    Process.exit(Process.whereis(Home), :kill)
    assert_receive {:state_changed, %{key: "humidity", old: nil, new: 0.5}}, 5_000
    assert_receive {:availability_changed, %{available: true}}, 5_000
    assert [%{id: ^id, name: "Temperature Sensor", available: true}] = Home.devices()
  end

  test "a device is unreachable when its subscription crashes and it is gone" do
    FakeSensor.serve(@passcode) |> FakeMDNS.serve()
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)
    Home.subscribe()

    :ok = Matter.pair(code)
    assert_receive {:availability_changed, %{device_id: id, available: true}}, 5_000
    [%{node_id: node_id}] = Matter.nodes()
    sensors = Sensors.whereis("matter", node_id)

    FakeSensor.stop_node(@passcode)
    Process.exit(sensors, :kill)
    assert_receive {:availability_changed, %{device_id: ^id, available: false}}, 5_000
    assert [%{available: false}] = Home.devices()
  end

  test "pairs the device that takes the code when another has the same short discriminator" do
    # Such as Huismus's own bridge, waiting for Apple Home with another code.
    real = FakeSensor.serve(@passcode)
    other = FakeSensor.serve_node(20_202_022)
    FakeMDNS.serve([other, real])
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)

    assert Matter.pair(code) == :ok
  end

  test "undoes a pairing it cannot save" do
    FakeSensor.serve(@passcode) |> FakeMDNS.serve()
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)

    # As on a full disk; the sandbox takes the trigger away again.
    Huismus.Repo.query!("""
    CREATE TRIGGER full_disk BEFORE INSERT ON matter_storage
    BEGIN SELECT RAISE(ABORT, 'disk is full'); END
    """)

    assert {:error, %Exqlite.Error{message: "disk is full"}} = Matter.pair(code)
    assert Matter.nodes() == []

    # Else the device keeps a controller that does not know it.
    assert FakeSensor.read_attribute(0, :operational_credentials, :commissioned_fabrics) ==
             {:ok, 0}
  end

  test "refuses a setup code that is not valid", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.MatterLive)
    html = view |> form("#pair-form", setup_code: "1234-567-8901") |> render_submit()
    assert html =~ "not a valid 11-digit setup code"
    refute has_element?(view, "#matter-pairing-status")
    assert Matter.nodes() == []
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end
end
