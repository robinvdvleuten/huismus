defmodule Huismus.Sun do
  @moduledoc """
  Pure NOAA solar equation calculations for local sunrise and sunset times.

  Uses the official zenith angle (`90.833°`, accounting for solar disc radius
  and atmospheric refraction). Returns `nil` for sunrise/sunset at latitudes
  experiencing polar night or midnight sun on the given date.
  """

  alias Huismus.Clock

  @zenith_deg 90.833
  @deg_to_rad :math.pi() / 180.0
  @rad_to_deg 180.0 / :math.pi()
  @minutes_per_day 1_440

  @doc """
  Computes `%{sunrise: Time.t() | nil, sunset: Time.t() | nil}` for `date` at
  `{latitude, longitude}` in `tz` (default `Huismus.Clock.time_zone/0`).
  """
  def times(%Date{} = date, latitude, longitude, tz \\ Clock.time_zone())
      when is_number(latitude) and is_number(longitude) do
    days_in_year = if Date.leap_year?(date), do: 366, else: 365
    gamma = 2.0 * :math.pi() / days_in_year * (Date.day_of_year(date) - 1)

    eqtime =
      229.18 *
        (0.000075 + 0.001868 * :math.cos(gamma) - 0.032077 * :math.sin(gamma) -
           0.014615 * :math.cos(2.0 * gamma) - 0.040849 * :math.sin(2.0 * gamma))

    decl =
      0.006918 - 0.399912 * :math.cos(gamma) + 0.070257 * :math.sin(gamma) -
        0.006758 * :math.cos(2.0 * gamma) + 0.000907 * :math.sin(2.0 * gamma) -
        0.002697 * :math.cos(3.0 * gamma) + 0.00148 * :math.sin(3.0 * gamma)

    lat_rad = latitude * @deg_to_rad
    zenith_rad = @zenith_deg * @deg_to_rad

    cos_ha =
      :math.cos(zenith_rad) / (:math.cos(lat_rad) * :math.cos(decl)) -
        :math.tan(lat_rad) * :math.tan(decl)

    if abs(cos_ha) > 1.0 do
      %{sunrise: nil, sunset: nil}
    else
      ha_deg = :math.acos(cos_ha) * @rad_to_deg
      sunrise_utc = 720.0 - 4.0 * (longitude + ha_deg) - eqtime
      sunset_utc = 720.0 - 4.0 * (longitude - ha_deg) - eqtime

      %{
        sunrise: utc_minutes_to_local_time(date, sunrise_utc, tz),
        sunset: utc_minutes_to_local_time(date, sunset_utc, tz)
      }
    end
  end

  @doc "Shifts `time` by `offset_minutes`, wrapping cleanly across midnight."
  def shift_time(%Time{} = time, offset_minutes) when is_integer(offset_minutes) do
    total = rem(time.hour * 60 + time.minute + offset_minutes, @minutes_per_day)
    total = if total < 0, do: total + @minutes_per_day, else: total
    Time.new!(div(total, 60), rem(total, 60), time.second)
  end

  defp utc_minutes_to_local_time(date, minutes, tz) do
    midnight_utc = DateTime.new!(date, ~T[00:00:00], "Etc/UTC")
    utc = DateTime.add(midnight_utc, round(minutes) * 60, :second)
    local = Clock.to_local(utc, tz)
    Time.new!(local.hour, local.minute, 0)
  end
end
