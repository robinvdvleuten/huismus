defmodule HuismusWeb.DeviceVisibilityTest do
  # Huismus.Home is one process for the whole app.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Home
  alias HuismusWeb.Capability

  @entry "visibility-test"

  setup do
    uid = "strip-#{System.unique_integer([:positive])}"
    on_exit(fn -> Home.remove_entry(@entry) end)

    Home.announce(@entry, %{
      uid: uid,
      name: "Power Strip",
      capabilities: [
        %{key: "temperature", kind: "temperature"},
        %{key: "humidity", kind: "humidity"},
        %{key: "smoke", kind: "smoke"},
        %{key: "on", kind: "on"}
      ]
    })

    Home.available(@entry, uid, true)

    Home.report(@entry, uid, %{
      "temperature" => 21.0,
      "humidity" => 0.5,
      "smoke" => false,
      "on" => true
    })

    device = Enum.find(Home.devices(), &(&1.entry == @entry and &1.uid == uid))
    %{id: device.id, uid: uid}
  end

  test "renames and hides capabilities, and survives re-announcement", %{
    conn: conn,
    id: id,
    uid: uid
  } do
    {:ok, view, _html} = live(conn, ~p"/devices/#{id}")

    view
    |> form("#device-form",
      device: %{
        name: "Hall Strip",
        hidden: false,
        capabilities: %{
          "temperature" => %{"name" => "Floor temp", "hidden" => "false"},
          "humidity" => %{"name" => "", "hidden" => "true"},
          "on" => %{"name" => "Coffee maker", "hidden" => "false"}
        }
      }
    )
    |> render_submit()

    # Custom names appear in Capability.index/1 for rule pickers.
    index = Capability.index(Home.devices())
    assert index[{id, "temperature"}].name == "Floor temp"
    assert index[{id, "on"}].name == "Coffee maker"

    # Re-announce WITHOUT humidity — settings survive in DB/memory.
    Home.announce(@entry, %{
      uid: uid,
      name: "Power Strip",
      capabilities: [
        %{key: "temperature", kind: "temperature"},
        %{key: "smoke", kind: "smoke"},
        %{key: "on", kind: "on"}
      ]
    })

    Home.announce(@entry, %{
      uid: uid,
      name: "Power Strip",
      capabilities: [
        %{key: "temperature", kind: "temperature"},
        %{key: "humidity", kind: "humidity"},
        %{key: "smoke", kind: "smoke"},
        %{key: "on", kind: "on"}
      ]
    })

    {:ok, home, _html} = live(conn, ~p"/")
    assert has_element?(home, "##{id}-temperature", "Floor temp 21.0 °C")
    assert has_element?(home, "##{id}-on-text", "Coffee maker On")
    refute has_element?(home, "##{id}-humidity")

    {:ok, device_view, _html} = live(conn, ~p"/devices/#{id}")
    assert has_element?(device_view, "#value-temperature", "Floor temp")
    assert has_element?(device_view, "#hidden-badge-humidity", "Hidden")
  end

  test "hides a device from HomeLive by default without suppressing safety alarms", %{
    conn: conn,
    id: id,
    uid: uid
  } do
    :ok = Home.describe(id, %{"hidden" => true})

    {:ok, home, _html} = live(conn, ~p"/")
    refute has_element?(home, "#device-#{id}")
    assert has_element?(home, "#toggle-hidden-devices", "Show 1 hidden device")

    home |> element("#toggle-hidden-devices") |> render_click()
    assert has_element?(home, "#device-#{id}")
    assert has_element?(home, "#toggle-hidden-devices", "Hide hidden devices")

    # Hide again and trigger smoke alarm: alarm MUST still show in #attention and #global-alarms.
    home |> element("#toggle-hidden-devices") |> render_click()
    refute has_element?(home, "#device-#{id}")

    Home.report(@entry, uid, %{"smoke" => true})
    assert has_element?(home, "#attention-#{id}", "Smoke")

    {:ok, settings_view, _html} = live(conn, ~p"/settings")
    assert has_element?(settings_view, "#global-alarm-#{id}", "Smoke")
  end
end
