defmodule Huismus.MatterTest do
  # The fake sensor, the fake responder and Huismus.Matter have global names.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Home
  alias Huismus.Matter
  alias Huismus.Matter.{FakeMDNS, FakeSensor}

  @passcode 20_202_021

  setup do
    # Leaves the shared controller as it found it, should a test fail halfway.
    on_exit(fn -> if Matter.device(), do: Matter.forget() end)
  end

  test "pairs from the page, follows the humidity and unpairs", %{conn: conn} do
    FakeSensor.serve(@passcode) |> FakeMDNS.serve()
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)
    Home.subscribe()
    {:ok, matter, _html} = live_isolated(conn, HuismusWeb.MatterLive)
    {:ok, view, _html} = live(conn, ~p"/")

    matter |> form("#pair-form", setup_code: code) |> render_submit()
    assert render_async(matter, 10_000) =~ "Paired as node"

    # A sensor outside a bridge: its measurements belong to the node.
    assert_receive {:state_changed, %{key: "humidity", new: 0.5, device_id: id}}, 5_000
    assert has_element?(view, "##{id}-humidity", "50.0 %")

    FakeSensor.update_attribute(1, :relative_humidity_measurement, :measured_value, 6180)
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", new: 0.618}}, 5_000
    assert has_element?(view, "##{id}-humidity", "61.8 %")

    # After a restart only the file in the data dir is left, and it is enough.
    flush()
    :ok = Supervisor.terminate_child(Huismus.Supervisor, Matter)
    {:ok, _pid} = Supervisor.restart_child(Huismus.Supervisor, Matter)
    assert_receive {:device_updated, ^id}, 5_000
    assert [%{id: ^id}] = Home.devices()

    FakeSensor.update_attribute(1, :relative_humidity_measurement, :measured_value, 4250)
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", new: 0.425}}, 5_000

    matter |> element("#unpair") |> render_click()
    assert render_async(matter, 10_000) =~ "Unpaired."
    assert Matter.device() == nil
    assert Home.devices() == []

    # The device dropped Huismus's fabric.
    assert FakeSensor.read_attribute(0, :operational_credentials, :commissioned_fabrics) ==
             {:ok, 0}
  end

  test "refuses a setup code that is not valid", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.MatterLive)
    view |> form("#pair-form", setup_code: "1234-567-8901") |> render_submit()
    assert render_async(view, 1_000) =~ "not a valid 11-digit setup code"
    assert Matter.device() == nil
  end

  defp flush do
    receive do
      _message -> flush()
    after
      0 -> :ok
    end
  end
end
