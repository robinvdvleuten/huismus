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
end
