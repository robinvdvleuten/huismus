defmodule HuismusWeb.HomeLiveTest do
  # The broker listens on one fixed port, and Huismus.Itho and Huismus.Home
  # are shared.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import Huismus.MqttCase

  alias Huismus.Home

  setup do
    Home.subscribe()
    on_exit(fn -> Home.remove_entry("itho") end)

    {:ok, addon} = connect()
    {:ok, [0]} = MqttX.Client.subscribe(addon, "itho/cmd", qos: 0)
    disconnect_on_exit(addon)

    # As the add-on does on connecting; Huismus.Itho may still hold another
    # test's "offline".
    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")

    :ok =
      MqttX.Client.publish(addon, "itho/deviceinfo", ~s|{"add-on_hwid":"58:2A:BD:00:00:02"}|)

    assert_receive {:device_updated, _id}
    # Another test's device may have been announced too.
    %{id: id} = Enum.find(Home.devices(), &(&1.uid == "58:2A:BD:00:00:02"))
    %{id: id}
  end

  test "sets the fan speed through the core", %{conn: conn, id: id} do
    {:ok, view, _html} = live(conn, ~p"/")

    view |> form("##{id}-fan_speed-form", fan_speed: "0.5") |> render_change()
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":128}|}
  end

  test "shows what the unit reports", %{conn: conn, id: id} do
    {:ok, view, _html} = live(conn, ~p"/")

    Huismus.Itho.record("itho/ithostatus", ~s|{"Temperature":17.6,"Filter dirty":1}|)

    assert has_element?(view, "##{id}-temperature", "17.6 °C")
    assert has_element?(view, "##{id}-filter_dirty", "yes")
  end
end
