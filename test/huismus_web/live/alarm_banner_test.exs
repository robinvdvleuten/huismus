defmodule HuismusWeb.AlarmBannerTest do
  # Shared Huismus.Home.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Home

  @entry "alarm-banner-test"

  setup do
    on_exit(fn -> Home.remove_entry(@entry) end)

    Home.announce(@entry, %{
      uid: "smoke-1",
      name: "Hall Smoke",
      capabilities: [%{key: "smoke", kind: "smoke"}]
    })

    Home.announce(@entry, %{
      uid: "leak-1",
      name: "Sink Leak",
      capabilities: [%{key: "water_leak", kind: "water_leak"}]
    })

    Home.available(@entry, "smoke-1", true)
    Home.available(@entry, "leak-1", true)
    Home.report(@entry, "smoke-1", %{"smoke" => false})
    Home.report(@entry, "leak-1", %{"water_leak" => false})

    smoke_id = Enum.find(Home.devices(), &(&1.uid == "smoke-1")).id
    leak_id = Enum.find(Home.devices(), &(&1.uid == "leak-1")).id
    %{smoke_id: smoke_id, leak_id: leak_id}
  end

  test "shows active smoke and water leak alarms on other pages and clears when resolved", %{
    conn: conn,
    smoke_id: smoke_id,
    leak_id: leak_id
  } do
    {:ok, rules_view, _html} = live(conn, ~p"/rules")
    {:ok, integrations_view, _html} = live(conn, ~p"/integrations")
    {:ok, device_view, _html} = live(conn, ~p"/devices/#{smoke_id}")
    {:ok, home_view, _html} = live(conn, ~p"/")

    refute has_element?(rules_view, "#global-alarms")
    refute has_element?(integrations_view, "#global-alarms")
    refute has_element?(device_view, "#global-alarms")
    refute has_element?(home_view, "#global-alarms")

    Home.report(@entry, "smoke-1", %{"smoke" => true})
    assert has_element?(rules_view, "#global-alarm-#{smoke_id}", "Hall Smoke")
    assert has_element?(integrations_view, "#global-alarm-#{smoke_id}", "Smoke")
    assert has_element?(device_view, "#global-alarm-#{smoke_id}", "Smoke")
    # HomeLive shows #attention already and does not duplicate #global-alarms.
    refute has_element?(home_view, "#global-alarms")
    assert has_element?(home_view, "#attention-#{smoke_id}", "Smoke")

    Home.report(@entry, "leak-1", %{"water_leak" => true})
    assert has_element?(rules_view, "#global-alarm-#{leak_id}", "Water leak")

    Home.report(@entry, "smoke-1", %{"smoke" => false})
    Home.report(@entry, "leak-1", %{"water_leak" => false})
    refute has_element?(rules_view, "#global-alarms")
    refute has_element?(integrations_view, "#global-alarms")
    refute has_element?(device_view, "#global-alarms")
  end
end
