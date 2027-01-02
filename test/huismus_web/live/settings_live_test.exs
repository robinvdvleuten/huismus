defmodule HuismusWeb.SettingsLiveTest do
  # Updates shared ETS settings cache.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.{Clock, Settings}

  setup do
    orig_loc = Application.get_env(:huismus, :location)

    on_exit(fn ->
      if orig_loc,
        do: Application.put_env(:huismus, :location, orig_loc),
        else: Application.delete_env(:huismus, :location)

      Settings.reset()
    end)

    :ok
  end

  test "saves, previews sun times, validates, and resets settings", %{conn: conn} do
    Application.delete_env(:huismus, :location)
    {:ok, view, _html} = live(conn, ~p"/settings")

    assert has_element?(view, "#location-settings-section")
    refute has_element?(view, "#sun-times-preview")
    refute has_element?(view, "#reset-settings")

    view
    |> form("#settings-form",
      settings: %{time_zone: "Not/AZone", latitude: "52.3676", longitude: ""}
    )
    |> render_submit()

    html = render(view)
    assert html =~ "is not a valid IANA time zone"
    assert html =~ "set both latitude and longitude, or neither"

    view
    |> form("#settings-form",
      settings: %{time_zone: "Europe/Amsterdam", latitude: "52.3676", longitude: "4.9041"}
    )
    |> render_submit()

    assert has_element?(view, "#settings-source", "Saved in Huismus")
    assert has_element?(view, "#sun-times-preview", "sunrise")
    assert has_element?(view, "#reset-settings")
    assert Clock.location() == {52.3676, 4.9041}

    view |> element("#reset-settings") |> render_click()
    refute has_element?(view, "#reset-settings")
    refute has_element?(view, "#sun-times-preview")
    assert Clock.location() == nil
  end

  test "populates coordinates and time zone from place autosuggest and live manual edits", %{
    conn: conn
  } do
    Application.delete_env(:huismus, :location)
    {:ok, view, _html} = live(conn, ~p"/settings")

    assert has_element?(view, "#place-search")
    assert has_element?(view, "#location-search[role='combobox']")
    assert has_element?(view, "#location-suggestions[role='listbox']")
    refute has_element?(view, "#sun-times-preview")

    # Picking a place fills the form and previews sun times before saving.
    render_hook(view, "pick_location", %{
      "latitude" => 52.36764,
      "longitude" => 4.90412,
      "time_zone" => "Europe/Berlin"
    })

    assert has_element?(view, "#settings-time-zone[value='Europe/Berlin']")
    assert has_element?(view, "#settings-latitude[value='52.3676']")
    assert has_element?(view, "#settings-longitude[value='4.9041']")
    assert has_element?(view, "#sun-times-preview", "sunrise")

    # Invalid or blank time_zone keeps the current time zone.
    render_hook(view, "pick_location", %{
      "latitude" => 52.0907,
      "longitude" => 5.1214,
      "time_zone" => "Invalid/Zone"
    })

    assert has_element?(view, "#settings-time-zone[value='Europe/Berlin']")
    assert has_element?(view, "#settings-latitude[value='52.0907']")
    assert has_element?(view, "#settings-longitude[value='5.1214']")

    view |> form("#settings-form") |> render_submit()
    assert Clock.time_zone() == "Europe/Berlin"
    assert Clock.location() == {52.0907, 5.1214}

    # Manual phx-change updates the sun-times preview live.
    view
    |> form("#settings-form", settings: %{latitude: "", longitude: ""})
    |> render_change()

    refute has_element?(view, "#sun-times-preview")
  end
end
