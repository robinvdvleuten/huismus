defmodule Huismus.Matter.SensorsTest do
  # The fake sensor and the sensors process have global names.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Matter.{Commissioner, Fabric, FakeSensor, Sensors}

  @moduletag :tmp_dir
  @passcode 20_202_021

  setup %{tmp_dir: dir} do
    port = FakeSensor.serve(@passcode)
    {:ok, fabric} = Fabric.load_or_create(Path.join(dir, "fabric"))
    {:ok, %{node_id: node_id}} = Commissioner.commission({127, 0, 0, 1}, port, @passcode, fabric)

    Sensors.subscribe()

    start_supervised!(
      {Sensors, fabric: fabric, address: {127, 0, 0, 1}, port: port, node_id: node_id}
    )

    assert_receive {:sensors, readings}, 5_000
    [{endpoint, %{humidity: 50.0}}] = Map.to_list(readings)

    %{endpoint: endpoint}
  end

  test "follows the humidity as it changes", %{conn: conn, endpoint: endpoint} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#humidity-#{endpoint}", "50.0 %")

    FakeSensor.update_attribute(endpoint, :relative_humidity_measurement, :measured_value, 6180)

    assert_receive {:sensors, %{^endpoint => %{humidity: 61.8}}}, 5_000
    assert Sensors.readings()[endpoint].humidity == 61.8
    assert has_element?(view, "#humidity-#{endpoint}", "61.8 %")
  end
end
