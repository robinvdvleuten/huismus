defmodule Huismus.IntegrationEntriesTest do
  # Mutates shared integration runtime and embedded MQTT broker.
  use Huismus.DataCase, async: false

  import Huismus.MqttCase

  alias Huismus.{Home, Integration}
  alias Huismus.Integration.{Entries, Entry, Manager}

  setup do
    orig_port = Application.fetch_env!(:huismus, :mqtt_port)
    orig_username = Application.fetch_env!(:huismus, :mqtt_username)
    orig_password = Application.fetch_env!(:huismus, :mqtt_password)

    on_exit(fn ->
      Application.put_env(:huismus, :mqtt_port, orig_port)
      Application.put_env(:huismus, :mqtt_username, orig_username)
      Application.put_env(:huismus, :mqtt_password, orig_password)
      Repo.delete_all(Entry)
      :ok = Manager.sync()
      Home.remove_entry("mqtt")
      Home.remove_entry("itho")
    end)

    %{orig_port: orig_port, orig_username: orig_username, orig_password: orig_password}
  end

  defp free_port do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :gen_tcp.close(socket)
    port
  end

  test "falls back to environment variables when no DB row exists", context do
    broker = Entries.broker()
    assert broker.source == :env
    assert broker.enabled
    assert broker.configured?
    assert broker.port == context.orig_port
    assert broker.username == context.orig_username
    assert broker.has_password?
    assert Entries.entry("mqtt").discovery_prefix == "homeassistant"
    assert Entries.entry("itho").enabled
  end

  test "saves broker config in SQLite, restarts broker live, and keeps password when blank" do
    new_port = free_port()

    assert {:ok, config} =
             Entries.save_broker(%{
               "enabled" => "true",
               "port" => Integer.to_string(new_port),
               "username" => "home",
               "password" => "secret-pass"
             })

    assert config.broker.source == :db
    assert config.broker.port == new_port
    assert config.broker.username == "home"
    assert Manager.broker_status() == %{running: true, port: new_port, error: nil}

    Process.flag(:trap_exit, true)
    assert {:error, _reason} = connect(port: new_port, username: "itho", password: "test")

    {:ok, client} = connect(port: new_port, username: "home", password: "secret-pass")
    disconnect_on_exit(client)

    # Blank password preserves the existing password.
    assert {:ok, updated} =
             Entries.save_broker(%{
               "enabled" => "true",
               "port" => Integer.to_string(new_port),
               "username" => "home2",
               "password" => ""
             })

    assert updated.broker.username == "home2"
    assert updated.broker.password == "secret-pass"

    {:ok, client2} =
      connect(
        port: new_port,
        client_id: "home2-client",
        username: "home2",
        password: "secret-pass"
      )

    disconnect_on_exit(client2)

    # Reset restores env defaults.
    assert {:ok, reset_cfg} = Entries.reset("mqtt_broker")
    assert reset_cfg.broker.source == :env
    assert reset_cfg.broker.port == Application.fetch_env!(:huismus, :mqtt_port)
  end

  test "rolls back broker save when the requested port is already in use" do
    {:ok, busy} = :gen_tcp.listen(0, [:binary, reuseaddr: false])
    {:ok, busy_port} = :inet.port(busy)
    on_exit(fn -> :gen_tcp.close(busy) end)

    orig_status = Manager.broker_status()

    assert {:error, {:broker_start_failed, _reason}} =
             Entries.save_broker(%{
               "enabled" => true,
               "port" => busy_port,
               "username" => "itho",
               "password" => "test"
             })

    assert Repo.get(Entry, "mqtt_broker") == nil
    assert Manager.broker_status() == orig_status
  end

  test "validates broker and discovery prefix inputs" do
    Application.delete_env(:huismus, :mqtt_username)
    Application.delete_env(:huismus, :mqtt_password)

    assert {:error, cs} =
             Entries.save_broker(%{
               "enabled" => true,
               "port" => 70_000,
               "username" => " ",
               "password" => ""
             })

    errors = errors_on(cs)
    assert errors.port != []
    assert errors.username != []
    assert errors.password != []

    assert {:error, cs} = Entries.save_mqtt(%{"discovery_prefix" => "ha/+/bad"})
    assert errors_on(cs).discovery_prefix != []

    assert {:error, cs} = Entries.save_mqtt(%{"discovery_prefix" => "/leading"})
    assert errors_on(cs).discovery_prefix != []
  end

  test "disabling and re-enabling itho and mqtt stops/starts processes and removes devices" do
    Home.subscribe()
    Home.announce("itho", %{uid: "itho-toggle-test", name: "Itho Test", capabilities: []})
    assert_receive {:device_updated, itho_id}

    assert {:ok, _} = Entries.save_itho(%{"enabled" => false})
    refute Manager.running?("itho")
    refute Huismus.Itho in Integration.all()
    assert_receive {:device_status_changed, %{device_id: ^itho_id, status: :removed}}
    assert Home.device(itho_id) == nil

    assert {:ok, _} = Entries.save_itho(%{"enabled" => true})
    assert Manager.running?("itho")
    assert Huismus.Itho in Integration.all()

    assert {:ok, _} = Entries.save_mqtt(%{"enabled" => false})
    refute Manager.running?("mqtt")
    refute Huismus.Mqtt in Integration.all()

    assert {:ok, _} = Entries.save_mqtt(%{"enabled" => true, "discovery_prefix" => "customha"})
    assert Manager.running?("mqtt")
    assert Huismus.Mqtt.status().prefix == "customha"

    {:ok, client} = connect(client_id: "custom-prefix-test")
    disconnect_on_exit(client)

    :ok =
      MqttX.Client.publish(
        client,
        "customha/switch/prefixed_plug/config",
        JSON.encode!(%{
          "state_topic" => "custom/plug",
          "command_topic" => "custom/plug/set",
          "device" => %{"identifiers" => ["prefixed_plug"], "name" => "Prefixed Plug"}
        })
      )

    assert_receive {:device_updated, _plug_id}, 1_000
    assert Enum.any?(Home.devices(), &(&1.uid == "prefixed_plug"))
  end
end
