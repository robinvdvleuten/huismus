defmodule HuismusWeb.Clock do
  @moduledoc "Moments as the clock on the wall has them."

  @doc "A moment, with its date when that is not today."
  def local(datetime) do
    local =
      datetime
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()
      |> NaiveDateTime.from_erl!()

    today? = NaiveDateTime.to_date(local) == NaiveDateTime.to_date(NaiveDateTime.local_now())
    Calendar.strftime(local, if(today?, do: "%H:%M", else: "%-d %b %H:%M"))
  end
end
