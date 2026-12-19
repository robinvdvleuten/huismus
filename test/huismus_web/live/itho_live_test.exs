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

  test "sends a command typed as JSON", %{conn: conn} do
    subscribed_addon()
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.IthoLive)

    view |> form("#command-form", command: ~s|{"vremote": "high"}|) |> render_submit()
    assert_receive {:mqtt, "itho/cmd", ~s|{"vremote":"high"}|}
  end

  test "sends nothing that is not a JSON object", %{conn: conn} do
    subscribed_addon()
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.IthoLive)

    html = view |> form("#command-form", command: "high") |> render_submit()
    assert html =~ "Enter a JSON object"
    refute_receive {:mqtt, "itho/cmd", _}
  end

  test "says so when the add-on is not connected", %{conn: conn} do
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.IthoLive)

    html = view |> form("#command-form", command: ~s|{"speed": 10}|) |> render_submit()
    assert html =~ "not connected"
  end
end
