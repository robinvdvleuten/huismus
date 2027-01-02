defmodule Huismus.IntegrationTest do
  # Changes the app's config.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Integration

  test "runs MQTT integrations only with a username for the broker", %{conn: conn} do
    username = Application.fetch_env!(:huismus, :mqtt_username)

    on_exit(fn ->
      Application.put_env(:huismus, :mqtt_username, username)
      :ok = Huismus.Integration.Manager.sync()
    end)

    assert Integration.all() == [Huismus.Itho, Huismus.Mqtt, Huismus.Matter]

    Application.delete_env(:huismus, :mqtt_username)
    :ok = Huismus.Integration.Manager.sync()
    assert Integration.all() == [Huismus.Matter]

    {:ok, view, _html} = live(conn, ~p"/integrations")
    assert has_element?(view, "#matter-section h2", "Matter")
    assert has_element?(view, "#mqtt-broker-section h2", "MQTT Broker")
    assert has_element?(view, "#mqtt-broker-status", "Not configured")
  end
end
