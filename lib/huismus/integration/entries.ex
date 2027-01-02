defmodule Huismus.Integration.Entries do
  @moduledoc """
  Reads, validates, and persists integration settings in SQLite, with
  environment variables acting as defaults when no database row exists.

  Changes are applied live through `Huismus.Integration.Manager` and broadcast
  as `:integrations_changed` on the `"integrations"` PubSub topic.
  """

  import Ecto.Changeset

  alias Huismus.Integration.{Entry, Manager}
  alias Huismus.Repo

  @topic "integrations"
  @default_port 1883
  @default_prefix "homeassistant"
  @ids ["mqtt_broker", "mqtt", "itho"]

  @doc "Subscribes to `:integrations_changed` broadcasts."
  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @topic)

  @doc "Broadcasts `:integrations_changed` to subscribers."
  def broadcast_changed,
    do: Phoenix.PubSub.broadcast(Huismus.PubSub, @topic, :integrations_changed)

  @doc "Returns the effective MQTT broker configuration (DB overrides env)."
  def broker do
    case Repo.get(Entry, "mqtt_broker", log: false) do
      %Entry{} = row ->
        username = non_blank(row.config["username"])
        password = non_empty(row.config["password"])

        %{
          enabled: row.enabled,
          configured?: username != nil and password != nil,
          port: parse_port(row.config["port"]) || @default_port,
          username: username,
          password: password,
          has_password?: password != nil,
          source: :db
        }

      nil ->
        env_broker()
    end
  end

  defp env_broker do
    username = non_blank(Application.get_env(:huismus, :mqtt_username))
    password = non_empty(Application.get_env(:huismus, :mqtt_password))

    if username != nil and password != nil do
      %{
        enabled: true,
        configured?: true,
        port: parse_port(Application.get_env(:huismus, :mqtt_port)) || @default_port,
        username: username,
        password: password,
        has_password?: true,
        source: :env
      }
    else
      %{
        enabled: false,
        configured?: false,
        port: parse_port(Application.get_env(:huismus, :mqtt_port)) || @default_port,
        username: nil,
        password: nil,
        has_password?: false,
        source: :default
      }
    end
  end

  @doc "Returns the effective configuration for `\"mqtt\"` or `\"itho\"`."
  def entry("mqtt") do
    default_prefix = Application.get_env(:huismus, :mqtt_discovery_prefix, @default_prefix)

    case Repo.get(Entry, "mqtt", log: false) do
      %Entry{} = row ->
        %{
          id: "mqtt",
          enabled: row.enabled,
          discovery_prefix: non_blank(row.config["discovery_prefix"]) || default_prefix,
          source: :db
        }

      nil ->
        %{
          id: "mqtt",
          enabled: true,
          discovery_prefix: default_prefix,
          source: :default
        }
    end
  end

  def entry("itho") do
    case Repo.get(Entry, "itho", log: false) do
      %Entry{} = row -> %{id: "itho", enabled: row.enabled, source: :db}
      nil -> %{id: "itho", enabled: true, source: :default}
    end
  end

  @doc "Returns the combined effective configuration for broker, MQTT Discovery, and Itho."
  def effective_config do
    %{
      broker: broker(),
      mqtt: entry("mqtt"),
      itho: entry("itho")
    }
  end

  @doc "Whether an integration entry is configured and enabled."
  def enabled?("matter"), do: true

  def enabled?(id) when id in ["itho", "mqtt"] do
    b = broker()
    b.enabled and b.configured? and entry(id).enabled
  end

  @doc "Validates, persists, and applies MQTT broker settings."
  def save_broker(params) when is_map(params) do
    current = broker()

    types = %{enabled: :boolean, port: :integer, username: :string, password: :string}

    defaults = %{
      enabled: current.enabled,
      port: current.port,
      username: current.username,
      password: nil
    }

    changeset =
      {defaults, types}
      |> cast(params, [:enabled, :port, :username, :password])
      |> update_change(:username, &(&1 && String.trim(&1)))
      |> validate_number(:port, greater_than_or_equal_to: 1, less_than_or_equal_to: 65_535)
      |> validate_broker_credentials(current.password)

    with {:ok, attrs} <- apply_action(changeset, :save) do
      password = non_empty(attrs.password) || current.password

      config = %{
        "port" => attrs.port || @default_port,
        "username" => non_blank(attrs.username),
        "password" => password
      }

      upsert_and_apply("mqtt_broker", "mqtt_broker", attrs.enabled, config)
    end
  end

  defp validate_broker_credentials(changeset, existing_password) do
    enabled? = get_field(changeset, :enabled)
    username = non_blank(get_field(changeset, :username))
    password = non_empty(get_field(changeset, :password)) || existing_password

    if enabled? do
      changeset =
        if username == nil,
          do: add_error(changeset, :username, "can't be blank"),
          else: changeset

      if password == nil,
        do: add_error(changeset, :password, "can't be blank"),
        else: changeset
    else
      changeset
    end
  end

  @doc "Validates, persists, and applies MQTT Discovery settings."
  def save_mqtt(params) when is_map(params) do
    current = entry("mqtt")

    types = %{enabled: :boolean, discovery_prefix: :string}
    defaults = %{enabled: current.enabled, discovery_prefix: current.discovery_prefix}

    changeset =
      {defaults, types}
      |> cast(params, [:enabled, :discovery_prefix])
      |> update_change(:discovery_prefix, &(&1 && String.trim(&1)))
      |> validate_required([:discovery_prefix])
      |> validate_length(:discovery_prefix, max: 100)
      |> validate_prefix(:discovery_prefix)

    with {:ok, attrs} <- apply_action(changeset, :save) do
      upsert_and_apply("mqtt", "mqtt", attrs.enabled, %{
        "discovery_prefix" => attrs.discovery_prefix
      })
    end
  end

  defp validate_prefix(changeset, field) do
    validate_change(changeset, field, fn ^field, value ->
      cond do
        String.contains?(value, ["#", "+"]) ->
          [{field, "cannot contain MQTT wildcards (# or +)"}]

        String.starts_with?(value, "/") or String.ends_with?(value, "/") ->
          [{field, "cannot start or end with /"}]

        true ->
          []
      end
    end)
  end

  @doc "Validates, persists, and applies Itho integration settings."
  def save_itho(params) when is_map(params) do
    current = entry("itho")

    changeset =
      {%{enabled: current.enabled}, %{enabled: :boolean}}
      |> cast(params, [:enabled])

    with {:ok, attrs} <- apply_action(changeset, :save) do
      upsert_and_apply("itho", "itho", attrs.enabled, %{})
    end
  end

  @doc "Deletes persisted settings for `id`, falling back to environment defaults."
  def reset(id) when id in @ids do
    previous = Repo.get(Entry, id, log: false)
    if previous, do: Repo.delete!(previous, log: false)

    config = effective_config()

    case Manager.apply_config(config) do
      :ok ->
        broadcast_changed()
        {:ok, config}

      {:error, _reason} = error ->
        restore_row(id, previous)
        error
    end
  end

  defp upsert_and_apply(id, integration, enabled, entry_config) do
    previous = Repo.get(Entry, id, log: false)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.insert!(
      %Entry{
        id: id,
        integration: integration,
        enabled: enabled,
        config: entry_config,
        inserted_at: now,
        updated_at: now
      },
      on_conflict: {:replace, [:enabled, :config, :updated_at]},
      conflict_target: :id,
      log: false
    )

    config = effective_config()

    case Manager.apply_config(config) do
      :ok ->
        broadcast_changed()
        {:ok, config}

      {:error, _reason} = error ->
        restore_row(id, previous)
        error
    end
  end

  defp restore_row(id, nil) do
    case Repo.get(Entry, id, log: false) do
      nil -> :ok
      row -> Repo.delete!(row, log: false)
    end
  end

  defp restore_row(_id, %Entry{} = previous) do
    Repo.insert!(previous,
      on_conflict: {:replace, [:enabled, :config, :updated_at]},
      conflict_target: :id,
      log: false
    )
  end

  defp parse_port(port) when is_integer(port) and port in 1..65_535, do: port
  defp parse_port(_port), do: nil

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil

  defp non_empty(value) when is_binary(value) and value != "", do: value
  defp non_empty(_value), do: nil
end
