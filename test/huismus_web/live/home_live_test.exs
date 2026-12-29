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
    Huismus.Itho.reset()

    # A unit of its own, as Home keeps what one had.
    uid = "58:2A:BD:#{System.unique_integer([:positive])}"
    :ok = MqttX.Client.publish(addon, "itho/deviceinfo", ~s|{"add-on_hwid":"#{uid}"}|)

    assert_receive {:device_updated, _id}
    # Another test's device may have been announced too.
    %{id: id} = Enum.find(Home.devices(), &(&1.uid == uid))
    %{id: id, addon: addon}
  end

  defp set(view, id, value),
    do: view |> form("##{id}-fan_speed-form", value: value) |> render_change()

  test "sets the fan speed, and says where it is going until it is there", %{conn: conn, id: id} do
    Huismus.Itho.record("itho/state", "51")
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "##{id}-fan_speed-text", "Fan speed 20 %")
    assert has_element?(view, "##{id}-fan_speed-preview[for='#{id}-fan_speed-slider']")
    assert has_element?(view, "##{id}-fan_speed-slider[data-scale='100'][data-unit='%']")

    set(view, id, "0.5")
    assert_receive {:mqtt, "itho/cmd", ~s|{"speed":128}|}
    assert has_element?(view, "##{id}-fan_speed-text", "Fan speed 20 %, going to 50 %")
    assert has_element?(view, "##{id}-fan_speed-slider[value='0.5']")

    Huismus.Itho.record("itho/state", "128")
    assert has_element?(view, "##{id}-fan_speed-text", "Fan speed 50 %")
    refute has_element?(view, "##{id}-fan_speed-text", "going to")
  end

  test "goes back when the device does not take it", %{conn: conn, id: id, addon: addon} do
    Huismus.Itho.record("itho/state", "51")
    {:ok, view, _html} = live(conn, ~p"/")
    # Gone without the broker saying so yet.
    MqttX.Client.unsubscribe(addon, "itho/cmd")

    set(view, id, "0.5")
    assert render_async(view) =~ "Not set: it cannot be reached."
    assert has_element?(view, "##{id}-fan_speed-slider[value='0.2']")
  end

  test "does not show as current what an unreachable device had", %{conn: conn, id: id} do
    Huismus.Itho.record("itho/state", "51")
    Huismus.Itho.record("itho/ithostatus", ~s|{"Temperature":17.6}|)
    {:ok, view, _html} = live(conn, ~p"/")
    refute has_element?(view, "#attention-#{id}")
    Huismus.Itho.record("itho/lwt", "offline")

    assert has_element?(view, "#device-#{id}", "Cannot be reached")

    assert has_element?(
             view,
             "##{id}-last",
             ~r/Unknown now\. .*Temperature 17\.6 °C.* at \d\d:\d\d\./
           )

    assert has_element?(view, "##{id}-fan_speed-slider[disabled][aria-valuetext=Unknown]")
    assert has_element?(view, "#attention-#{id}", "Last heard at")
  end

  test "shows an unknown speed as an empty slider until one comes", %{conn: conn, id: id} do
    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "##{id}-fan_speed-slider[aria-valuetext=Unknown]")

    Huismus.Itho.record("itho/state", "84")
    assert has_element?(view, "##{id}-fan_speed-text", "Fan speed 33 %")
    assert has_element?(view, "##{id}-fan_speed-slider[aria-valuetext='33 %']")
  end

  test "shows what the unit reports, and what is wrong with it", %{conn: conn, id: id} do
    {:ok, view, _html} = live(conn, ~p"/")
    Huismus.Itho.record("itho/ithostatus", ~s|{"Temperature":17.6,"Filter dirty":1}|)

    assert has_element?(view, "##{id}-temperature", "Temperature 17.6 °C")
    assert has_element?(view, "#attention-#{id}", "Filter dirty")
  end
end
