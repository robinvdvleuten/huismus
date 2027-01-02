defmodule Huismus.Clock do
  @moduledoc """
  Explicit time zone conversion for UTC timestamps.

  All timestamps in Huismus are stored and exchanged in UTC. Rules and the UI
  convert them to the configured IANA time zone (default `"Europe/Amsterdam"`),
  without relying on the host OS's `TZ` setting.
  """

  require Logger

  @default_time_zone "Europe/Amsterdam"

  @doc "The configured IANA time zone."
  def time_zone,
    do:
      Huismus.Settings.cached_time_zone() ||
        Application.get_env(:huismus, :time_zone, @default_time_zone)

  @doc "The configured `{latitude, longitude}` pair, or `nil` when unset."
  def location,
    do: Huismus.Settings.cached_location() || Application.get_env(:huismus, :location)

  @doc "Shifts a UTC `DateTime` into `time_zone`."
  def to_local(%DateTime{} = datetime, tz \\ time_zone()) do
    case DateTime.shift_zone(datetime, tz) do
      {:ok, shifted} ->
        shifted

      {:error, reason} ->
        Logger.warning(
          "invalid time zone #{inspect(tz)} (#{inspect(reason)}), falling back to #{@default_time_zone}"
        )

        DateTime.shift_zone!(datetime, @default_time_zone)
    end
  end

  @doc "The wall-clock `Time` of `datetime` in `time_zone`."
  def local_time(%DateTime{} = datetime, tz \\ time_zone()),
    do: datetime |> to_local(tz) |> DateTime.to_time()

  @doc "The calendar `Date` of `datetime` in `time_zone`."
  def local_date(%DateTime{} = datetime, tz \\ time_zone()),
    do: datetime |> to_local(tz) |> DateTime.to_date()
end
