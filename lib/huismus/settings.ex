defmodule Huismus.Settings do
  @moduledoc """
  Household-wide settings (`time_zone` and `{latitude, longitude}`) stored in
  SQLite (`settings` singleton row `id: 1`) with environment variables acting
  as fallback defaults.

  Overrides are mirrored into an ETS cache (`:huismus_settings_cache`) so
  `Huismus.Clock` never hits the database on hot paths or inside async tests.
  """

  import Ecto.Changeset

  alias Huismus.Repo
  alias Huismus.Settings.Setting

  @table :huismus_settings_cache
  @topic "settings"
  @default_time_zone "Europe/Amsterdam"

  @doc "Subscribes to `:settings_changed` broadcasts."
  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @topic)

  @doc "Ensures the public-read ETS cache table exists."
  def ensure_table do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, read_concurrency: true])
    end

    :ok
  end

  @doc "Loads persisted settings overrides from SQLite into ETS."
  def load_cache do
    ensure_table()
    row = Repo.get(Setting, 1)
    put_cache(row)
    :ok
  end

  @doc "Returns the cached time zone override, or `nil` when unset."
  def cached_time_zone do
    case cached_overrides() do
      %{time_zone: tz} when is_binary(tz) and tz != "" -> tz
      _ -> nil
    end
  end

  @doc "Returns the cached `{latitude, longitude}` override, or `nil` when unset."
  def cached_location do
    case cached_overrides() do
      %{location: {lat, lon}} when is_number(lat) and is_number(lon) -> {lat, lon}
      _ -> nil
    end
  end

  @doc "Returns the effective household settings and their source."
  def get do
    case Repo.get(Setting, 1) do
      %Setting{} = row ->
        env_tz = Application.get_env(:huismus, :time_zone, @default_time_zone)
        env_loc = Application.get_env(:huismus, :location)

        {lat, lon} =
          cond do
            is_number(row.latitude) and is_number(row.longitude) -> {row.latitude, row.longitude}
            match?({_, _}, env_loc) -> env_loc
            true -> {nil, nil}
          end

        %{
          time_zone: non_blank(row.time_zone) || env_tz,
          latitude: lat,
          longitude: lon,
          source: :db,
          has_db?: true
        }

      nil ->
        env_tz = Application.get_env(:huismus, :time_zone)
        env_loc = Application.get_env(:huismus, :location)
        {lat, lon} = if match?({_, _}, env_loc), do: env_loc, else: {nil, nil}

        source =
          if non_blank(env_tz) != nil or match?({_, _}, env_loc), do: :env, else: :default

        %{
          time_zone: non_blank(env_tz) || @default_time_zone,
          latitude: lat,
          longitude: lon,
          source: source,
          has_db?: false
        }
    end
  end

  @doc "Validates, persists, caches, and broadcasts household settings."
  def save(params) when is_map(params) do
    types = %{time_zone: :string, latitude: :float, longitude: :float}
    defaults = %{time_zone: nil, latitude: nil, longitude: nil}

    changeset =
      {defaults, types}
      |> cast(params, [:time_zone, :latitude, :longitude])
      |> update_change(:time_zone, &(&1 && String.trim(&1)))
      |> validate_time_zone()
      |> validate_number(:latitude, greater_than_or_equal_to: -90, less_than_or_equal_to: 90)
      |> validate_number(:longitude, greater_than_or_equal_to: -180, less_than_or_equal_to: 180)
      |> validate_location_pair()

    with {:ok, attrs} <- apply_action(changeset, :save) do
      now = DateTime.utc_now() |> DateTime.truncate(:second)

      row = %Setting{
        id: 1,
        time_zone: non_blank(attrs.time_zone),
        latitude: attrs.latitude,
        longitude: attrs.longitude,
        inserted_at: now,
        updated_at: now
      }

      Repo.insert!(row,
        on_conflict: {:replace, [:time_zone, :latitude, :longitude, :updated_at]},
        conflict_target: :id
      )

      put_cache(row)
      broadcast_changed()
      {:ok, get()}
    end
  end

  @doc "Deletes persisted household settings, falling back to environment defaults."
  def reset do
    case Repo.get(Setting, 1) do
      nil -> :ok
      row -> Repo.delete!(row)
    end

    put_cache(nil)
    broadcast_changed()
    {:ok, get()}
  end

  defp put_cache(nil) do
    ensure_table()
    :ets.insert(@table, {:overrides, %{time_zone: nil, location: nil}})
  end

  defp put_cache(%Setting{} = row) do
    ensure_table()

    location =
      if is_number(row.latitude) and is_number(row.longitude),
        do: {row.latitude, row.longitude},
        else: nil

    :ets.insert(@table, {:overrides, %{time_zone: non_blank(row.time_zone), location: location}})
  end

  defp cached_overrides do
    case :ets.whereis(@table) do
      :undefined ->
        nil

      tid ->
        case :ets.lookup(tid, :overrides) do
          [{:overrides, overrides}] -> overrides
          [] -> nil
        end
    end
  end

  defp validate_time_zone(changeset) do
    case non_blank(get_field(changeset, :time_zone)) do
      nil ->
        changeset

      tz ->
        case DateTime.shift_zone(~U[2026-01-01 00:00:00Z], tz) do
          {:ok, _dt} -> changeset
          {:error, _reason} -> add_error(changeset, :time_zone, "is not a valid IANA time zone")
        end
    end
  end

  defp validate_location_pair(changeset) do
    lat = get_field(changeset, :latitude)
    lon = get_field(changeset, :longitude)

    cond do
      lat != nil and lon == nil ->
        add_error(changeset, :longitude, "set both latitude and longitude, or neither")

      lat == nil and lon != nil ->
        add_error(changeset, :latitude, "set both latitude and longitude, or neither")

      true ->
        changeset
    end
  end

  defp broadcast_changed do
    Phoenix.PubSub.broadcast(Huismus.PubSub, @topic, :settings_changed)
    Huismus.Rules.broadcast_ran()
  end

  defp non_blank(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp non_blank(_value), do: nil
end
