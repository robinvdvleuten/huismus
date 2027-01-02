defmodule HuismusWeb.MqttLiveTest do
  # Shared embedded MQTT broker and Huismus.Mqtt.
  use HuismusWeb.ConnCase, async: false

  import Huismus.MqttCase
  import Phoenix.LiveViewTest

  alias Huismus.{Home, Mqtt}

  setup do
    Mqtt.reset()
    Mqtt.subscribe()
    on_exit(fn -> Home.remove_entry("mqtt") end)
  end

  test "shows broker port, connected clients, discovered devices, and last message", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/integrations")
    mqtt = find_live_child(view, "mqtt")

    port = Application.fetch_env!(:huismus, :mqtt_port)
    assert has_element?(mqtt, "#mqtt-status", "Listening on port #{port}")
    assert has_element?(mqtt, "#mqtt-devices", "0 devices")

    {:ok, client} = connect(client_id: "mqtt-live-test")
    disconnect_on_exit(client)
    assert_receive {:mqtt, %{clients: 1}}, 1_000
    assert has_element?(mqtt, "#mqtt-clients", "1 client")

    :ok =
      MqttX.Client.publish(
        client,
        "homeassistant/switch/live_plug/config",
        JSON.encode!(%{
          "state_topic" => "live/plug",
          "command_topic" => "live/plug/set",
          "device" => %{"identifiers" => ["live_plug"], "name" => "Live Plug"}
        })
      )

    assert_receive {:mqtt, %{devices: 1}}, 1_000
    assert has_element?(mqtt, "#mqtt-devices", "1 device")
    assert has_element?(mqtt, "#mqtt-last-seen")
  end
end
