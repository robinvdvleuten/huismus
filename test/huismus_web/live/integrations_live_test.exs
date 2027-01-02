defmodule HuismusWeb.IntegrationsLiveTest do
  # Mutates shared integration runtime and embedded MQTT broker.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Home
  alias Huismus.Integration.{Entries, Entry, Manager}

  setup do
    orig_port = Application.fetch_env!(:huismus, :mqtt_port)
    orig_username = Application.fetch_env!(:huismus, :mqtt_username)
    orig_password = Application.fetch_env!(:huismus, :mqtt_password)

    on_exit(fn ->
      Application.put_env(:huismus, :mqtt_port, orig_port)
      Application.put_env(:huismus, :mqtt_username, orig_username)
      Application.put_env(:huismus, :mqtt_password, orig_password)
      Huismus.Repo.delete_all(Entry)
      :ok = Manager.sync()
      Home.remove_entry("mqtt")
      Home.remove_entry("itho")
    end)

    :ok
  end

  test "shows broker settings, never echoes password, and allows toggling integrations", %{
    conn: conn
  } do
    {:ok, view, html} = live(conn, ~p"/integrations")

    assert has_element?(view, "#matter-section")
    assert has_element?(view, "#mqtt-broker-section")
    assert has_element?(view, "#mqtt-broker-source", "Environment variables")
    assert has_element?(view, "#mqtt-section")
    assert has_element?(view, "#itho-section")

    refute html =~ ~s(value="test")

    view |> element("#itho-toggle") |> render_click()
    refute Manager.running?("itho")
    assert has_element?(view, "#itho-disabled-note", "Disabled.")

    view |> element("#itho-toggle") |> render_click()
    assert Manager.running?("itho")
    assert has_element?(view, "#itho-online")

    view
    |> form("#mqtt-config-form", mqtt: %{discovery_prefix: "myhome"})
    |> render_submit()

    assert Entries.entry("mqtt").discovery_prefix == "myhome"
    assert Huismus.Mqtt.status().prefix == "myhome"
  end

  test "saves and resets broker configuration with validation and secret redaction", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/integrations")

    view
    |> form("#mqtt-broker-form",
      broker: %{enabled: true, port: 0, username: "home", password: "top-secret-value"}
    )
    |> render_submit()

    html = render(view)
    assert html =~ "must be greater than or equal to 1"
    refute html =~ "top-secret-value"

    {:ok, socket} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)

    view
    |> form("#mqtt-broker-form",
      broker: %{enabled: true, port: port, username: "home", password: "top-secret-value"}
    )
    |> render_submit()

    html = render(view)
    assert has_element?(view, "#mqtt-broker-status", "Running on port #{port}")
    assert has_element?(view, "#mqtt-broker-source", "Saved in Huismus")
    assert has_element?(view, "#reset-mqtt-broker")
    refute html =~ "top-secret-value"

    view |> element("#reset-mqtt-broker") |> render_click()
    assert has_element?(view, "#mqtt-broker-source", "Environment variables")
    refute has_element?(view, "#reset-mqtt-broker")
  end
end
