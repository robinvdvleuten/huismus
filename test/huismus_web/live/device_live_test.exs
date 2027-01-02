defmodule HuismusWeb.DeviceLiveTest do
  # Huismus.Home is one process for the whole app.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Home

  @entry "device-page-test"

  setup do
    on_exit(fn -> Home.remove_entry(@entry) end)
    [first, second] = for _ <- 1..2, do: "u#{System.unique_integer([:positive])}"
    humidity = %{key: "humidity", kind: "humidity"}

    for uid <- [first, second],
        do: Home.announce(@entry, %{uid: uid, name: "Sensor T1", capabilities: [humidity]})

    %{first: id(first), second: id(second)}
  end

  defp id(uid), do: Enum.find(Home.devices(), &(&1.uid == uid)).id

  defp save(conn, id, params) do
    {:ok, view, _html} = live(conn, ~p"/devices/#{id}")
    view |> form("#device-form", device: Map.take(params, [:name, :area_id])) |> render_change()
    view |> form("#device-form", device: params) |> render_submit()
    view
  end

  test "gives a device a name and a new area, and another one the same area", context do
    %{conn: conn, first: first, second: second} = context
    view = save(conn, first, %{name: "Humidity", area_id: "new", new_area: "Bathroom"})
    assert_redirect(view, ~p"/#device-#{first}")
    [area] = Home.areas()

    view = save(conn, second, %{name: "", area_id: area.id})
    assert_redirect(view, ~p"/#device-#{second}")

    {:ok, view, _html} = live(conn, ~p"/")
    assert has_element?(view, "#area-#{area.id} h2", "Bathroom")
    assert has_element?(view, "#area-#{area.id} li", "Humidity")
    assert has_element?(view, "#area-#{area.id} li", "Sensor T1")
  end

  test "shows what the device reports, and keeps what is typed meanwhile", context do
    %{conn: conn, first: id} = context
    uid = Enum.find(Home.devices(), &(&1.id == id)).uid
    Home.available(@entry, uid, true)
    Home.report(@entry, uid, %{"humidity" => 0.5})

    above = %{"above" => %{"of" => [id, "humidity"], "than" => 0.7, "margin" => 0.1}}
    # A rule for a device of another entry, that looks at this one.
    Home.announce(@entry, %{uid: "fan", name: "Fan", capabilities: [fan_speed()]})
    set = %{id("fan") => %{"fan_speed" => 1}}
    lines = [%{"id" => "a", "if" => above, "set" => set}]
    {:ok, rule} = Huismus.Rules.save(%{"version" => 1, "kind" => "while", "lines" => lines})

    {:ok, view, _html} = live(conn, ~p"/devices/#{id}")
    assert has_element?(view, "#device-uid", uid)
    assert has_element?(view, "#value-humidity", ~r/50\.0 % *\n? *· \d\d:\d\d/)
    assert has_element?(view, "#device-rules a[href='/rules#rule-#{rule.id}']", "rule 1")

    view |> form("#device-form", device: %{name: "Bath"}) |> render_change()
    Home.available(@entry, uid, false)
    assert has_element?(view, "#device-now", "Cannot be reached")
    assert has_element?(view, "#value-humidity", ~r/unknown.*50\.0 % at/s)
    assert has_element?(view, "#device-form input[value=Bath]")
  end

  defp fan_speed, do: %{key: "fan_speed", kind: "fan_speed"}

  test "asks for the name of a new area", %{conn: conn, first: first} do
    view = save(conn, first, %{name: "", area_id: "new", new_area: " "})
    assert has_element?(view, "#device-form", "can't be blank")
    assert Home.areas() == []
  end

  test "renames an area, and deletes it without its devices", %{conn: conn, first: first} do
    {:ok, area} = Home.add_area("Bath")
    {:ok, _other} = Home.add_area("Garden")
    :ok = Home.describe(first, %{"area_id" => area.id})

    {:ok, view, _html} = live(conn, ~p"/areas/#{area.id}")
    view |> form("#area-form", area: %{name: "Garden"}) |> render_submit()
    assert has_element?(view, "#area-form", "has already been taken")
    view |> form("#area-form", area: %{name: "Bathroom"}) |> render_submit()
    assert_redirect(view, ~p"/#area-#{area.id}")

    {:ok, home, _html} = live(conn, ~p"/")
    assert has_element?(home, "#area-#{area.id} h2", "Bathroom")

    {:ok, view, _html} = live(conn, ~p"/areas/#{area.id}")
    view |> element("#delete-area") |> render_click()
    assert_redirect(view, ~p"/")

    # The other page follows, and still shows an area without a device.
    refute has_element?(home, "#area-#{area.id}")
    assert has_element?(home, "#area-none li", "Sensor T1")
    assert has_element?(home, "section", "No devices here.")
  end

  test "goes home when the device or area is gone", %{conn: conn} do
    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/devices/nope")
    assert {:error, {:live_redirect, %{to: "/"}}} = live(conn, ~p"/areas/0")
  end

  test "shows sparklines and switches between 24h and 7d when history exists", %{conn: conn} do
    uid = "hist-#{System.unique_integer([:positive])}"

    Home.announce(@entry, %{
      uid: uid,
      name: "Meter",
      capabilities: [
        %{key: "temperature", kind: "temperature"},
        %{key: "energy", kind: "energy"}
      ]
    })

    device_id = id(uid)

    {:ok, view, _html} = live(conn, ~p"/devices/#{device_id}")
    refute has_element?(view, "#device-history")

    now = DateTime.utc_now() |> DateTime.truncate(:second)
    :ok = Huismus.History.record_sample(device_id, "temperature", 19.0, DateTime.add(now, -3600))
    :ok = Huismus.History.record_sample(device_id, "temperature", 22.5, now)

    :ok =
      Huismus.History.record_sample(
        device_id,
        "temperature",
        15.0,
        DateTime.add(now, -3 * 86_400)
      )

    :ok = Huismus.History.record_sample(device_id, "energy", 10.0, DateTime.add(now, -3600))
    :ok = Huismus.History.record_sample(device_id, "energy", 12.5, now)

    {:ok, view, _html} = live(conn, ~p"/devices/#{device_id}")
    assert has_element?(view, "#device-history")
    assert has_element?(view, "#history-temperature")
    assert has_element?(view, "#sparkline-temperature")
    assert has_element?(view, "#history-summary-temperature", "19.0 °C – 22.5 °C")
    assert has_element?(view, "#history-energy")
    assert has_element?(view, "#sparkline-energy")
    assert has_element?(view, "#history-summary-energy", "Total 2.50 kWh")

    view |> element("#history-range-week") |> render_click()
    assert has_element?(view, "#history-summary-temperature", "15.0 °C – 22.5 °C")

    view |> element("#history-range-day") |> render_click()
    assert has_element?(view, "#history-summary-temperature", "19.0 °C – 22.5 °C")
  end
end
