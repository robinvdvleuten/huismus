defmodule HuismusWeb.Clock do
  @moduledoc "Moments as the clock on the wall has them."

  alias Huismus.Clock

  @doc "A moment in the configured time zone, with its date when that is not today."
  def local(
        %DateTime{} = datetime,
        now \\ DateTime.utc_now(),
        tz \\ Clock.time_zone()
      ) do
    local = Clock.to_local(datetime, tz)
    today? = DateTime.to_date(local) == DateTime.to_date(Clock.to_local(now, tz))
    Calendar.strftime(local, if(today?, do: "%H:%M", else: "%-d %b %H:%M"))
  end

  @doc "A moment with seconds, in the configured time zone."
  def local_seconds(%DateTime{} = datetime, tz \\ Clock.time_zone()),
    do: datetime |> Clock.to_local(tz) |> Calendar.strftime("%H:%M:%S")

  @doc "A wall-clock `Time` formatted as `HH:MM`."
  def format_time(%Time{} = time), do: Calendar.strftime(time, "%H:%M")
end
