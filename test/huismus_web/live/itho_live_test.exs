defmodule HuismusWeb.IthoLiveTest do
  # The broker listens on one fixed port and Huismus.Itho is shared.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Huismus.MqttCase

  defp subscribed_addon do
    {:ok, addon} = connect()
    {:ok, [0]} = MqttX.Client.subscribe(addon, "itho/cmd", qos: 0)
    disconnect_on_exit(addon)
  end

  test "sends a speed preset to the add-on", %{conn: conn} do
    subscribed_addon()
    {:ok, view, _html} = live(conn, ~p"/")

    assert view |> element("button", "Medium · 128") |> render_click() =~ "Sent"
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":128}|}
  end

  test "sends the speed from the slider", %{conn: conn} do
    subscribed_addon()
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#speed-form", speed: "200") |> render_submit()
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":200}|}
  end

  test "sends a command typed as JSON", %{conn: conn} do
    subscribed_addon()
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("#command-form", command: ~s|{"vremote": "high"}|) |> render_submit()
    assert_receive {:mqtt, "itho/cmd", ~s|{"vremote":"high"}|}
  end

  test "sends nothing that is not a JSON object", %{conn: conn} do
    subscribed_addon()
    {:ok, view, _html} = live(conn, ~p"/")

    html = view |> form("#command-form", command: "high") |> render_submit()
    assert html =~ "Enter a JSON object"
    refute_receive {:mqtt, "itho/cmd", _}
  end

  test "says so when the add-on is not connected", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    assert view |> element("button", "Low · 64") |> render_click() =~ "not connected"
  end

  test "shows the readings the add-on reports", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/")

    Huismus.Itho.record("itho/ithostatus", ~s|{"temp":17.6,"CO2level (ppm)":"not available"}|)

    assert has_element?(view, ".list-row", "17.6")
    refute has_element?(view, ".list-row", "CO2level")
  end
end
