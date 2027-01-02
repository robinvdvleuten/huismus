defmodule Huismus.SettingsTest do
  # Updates shared ETS settings cache and Application env.
  use Huismus.DataCase, async: false

  alias Huismus.{Clock, Settings}

  setup do
    orig_tz = Application.get_env(:huismus, :time_zone)
    orig_loc = Application.get_env(:huismus, :location)

    on_exit(fn ->
      if orig_tz,
        do: Application.put_env(:huismus, :time_zone, orig_tz),
        else: Application.delete_env(:huismus, :time_zone)

      if orig_loc,
        do: Application.put_env(:huismus, :location, orig_loc),
        else: Application.delete_env(:huismus, :location)

      Settings.reset()
    end)

    :ok
  end

  test "falls back to environment defaults when no DB row exists" do
    Application.put_env(:huismus, :time_zone, "Europe/London")
    Application.put_env(:huismus, :location, {51.5072, -0.1276})

    settings = Settings.get()
    assert settings.source == :env
    refute settings.has_db?
    assert settings.time_zone == "Europe/London"
    assert settings.latitude == 51.5072
    assert settings.longitude == -0.1276
  end

  test "saves overrides to SQLite and updates ETS cache read by Clock" do
    Application.put_env(:huismus, :time_zone, "Europe/Amsterdam")
    Application.delete_env(:huismus, :location)

    assert {:ok, saved} =
             Settings.save(%{
               "time_zone" => "America/New_York",
               "latitude" => "40.7128",
               "longitude" => "-74.006"
             })

    assert saved.source == :db
    assert saved.has_db?
    assert Clock.time_zone() == "America/New_York"
    assert Clock.location() == {40.7128, -74.006}

    assert {:ok, reset} = Settings.reset()
    assert reset.source == :env
    refute reset.has_db?
    assert Clock.time_zone() == "Europe/Amsterdam"
    assert Clock.location() == nil
  end

  test "validates time zone, coordinate bounds, and lat/lon pairing" do
    assert {:error, cs} =
             Settings.save(%{
               "time_zone" => "Mars/Olympus",
               "latitude" => "99",
               "longitude" => ""
             })

    errors = errors_on(cs)
    assert errors.time_zone != []
    assert errors.latitude != []
    assert errors.longitude != []

    assert {:error, cs} = Settings.save(%{"latitude" => "", "longitude" => "4.9"})
    assert errors_on(cs).latitude != []
  end
end
