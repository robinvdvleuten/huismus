defmodule Huismus.ClockTest do
  use ExUnit.Case, async: true

  alias Huismus.Clock
  alias HuismusWeb.Clock, as: WebClock

  test "shifts UTC timestamps across DST boundaries explicitly" do
    winter = ~U[2026-01-15 12:30:00Z]
    summer = ~U[2026-07-15 12:30:00Z]

    assert Clock.local_time(winter, "Europe/Amsterdam") == ~T[13:30:00]
    assert Clock.local_time(summer, "Europe/Amsterdam") == ~T[14:30:00]
    assert Clock.local_time(summer, "America/New_York") == ~T[08:30:00]
  end

  test "formats same-day and other-day timestamps in the given time zone" do
    now = ~U[2026-07-15 22:30:00Z]
    # 00:30 on 16 Jul in Europe/Amsterdam, still 15 Jul in UTC.
    earlier_same_local_day = ~U[2026-07-15 22:05:00Z]
    previous_local_day = ~U[2026-07-15 21:55:00Z]

    assert WebClock.local(earlier_same_local_day, now, "Europe/Amsterdam") == "00:05"
    assert WebClock.local(previous_local_day, now, "Europe/Amsterdam") == "15 Jul 23:55"
    assert WebClock.local_seconds(earlier_same_local_day, "Europe/Amsterdam") == "00:05:00"
  end
end
