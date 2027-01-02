defmodule Huismus.SunTest do
  use ExUnit.Case, async: true

  alias Huismus.Sun

  test "computes sunrise and sunset for Amsterdam across solstice and equinox" do
    # Summer solstice (CEST = UTC+2): ~05:19 / ~22:06
    summer = Sun.times(~D[2026-06-21], 52.3676, 4.9041, "Europe/Amsterdam")
    assert summer.sunrise.hour == 5
    assert summer.sunrise.minute in 10..28
    assert summer.sunset.hour == 22
    assert summer.sunset.minute in 0..15

    # Winter solstice (CET = UTC+1): ~08:47 / ~16:28
    winter = Sun.times(~D[2026-12-21], 52.3676, 4.9041, "Europe/Amsterdam")
    assert winter.sunrise.hour == 8
    assert winter.sunrise.minute in 38..56
    assert winter.sunset.hour == 16
    assert winter.sunset.minute in 20..38

    # Spring equinox (CET = UTC+1): ~06:44 / ~18:52
    equinox = Sun.times(~D[2026-03-20], 52.3676, 4.9041, "Europe/Amsterdam")
    assert equinox.sunrise.hour == 6
    assert equinox.sunrise.minute in 35..55
    assert equinox.sunset.hour == 18
    assert equinox.sunset.minute in 42..59
  end

  test "returns nil during polar day and polar night" do
    assert Sun.times(~D[2026-06-21], 75.0, 15.0, "UTC") == %{sunrise: nil, sunset: nil}
    assert Sun.times(~D[2026-12-21], 75.0, 15.0, "UTC") == %{sunrise: nil, sunset: nil}
  end

  test "shift_time wraps across midnight in both directions" do
    assert Sun.shift_time(~T[23:45:00], 30) == ~T[00:15:00]
    assert Sun.shift_time(~T[00:10:00], -25) == ~T[23:45:00]
    assert Sun.shift_time(~T[18:00:00], 0) == ~T[18:00:00]
  end
end
