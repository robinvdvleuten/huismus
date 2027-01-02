defmodule Huismus.IntegrationTest do
  # Changes the app's config.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Integration

  test "runs MQTT integrations only with a username for the broker", %{conn: conn} do
    username = Application.fetch_env!(:huismus, :mqtt_username)
    on_exit(fn -> Application.put_env(:huismus, :mqtt_username, username) end)

    assert Integration.all() == [Huismus.Itho, Huismus.Mqtt, Huismus.Matter]

    Application.delete_env(:huismus, :mqtt_username)
    assert Integration.all() == [Huismus.Matter]

    {:ok, view, _html} = live(conn, ~p"/integrations")
    assert has_element?(view, "h2", "Matter")
    refute has_element?(view, "h2", "Itho")
    refute has_element?(view, "h2", "MQTT")
  end
end
