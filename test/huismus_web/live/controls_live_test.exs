defmodule HuismusWeb.ControlsLiveTest do
  # Huismus.Home is shared across tests.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Home

  @entry "controls-test"

  defmodule StubIntegration do
    @behaviour Huismus.Integration

    @impl true
    def configured?, do: true

    @impl true
    def manifest, do: %{id: "controls-test", name: "Controls Test", kinds: []}

    @impl true
    def child_spec(_opts), do: %{id: __MODULE__, start: {Task, :start_link, [fn -> :ok end]}}

    @impl true
    def command(_entry, uid, values) do
      case :persistent_term.get({__MODULE__, :reply}, :ok) do
        :ok ->
          if pid = :persistent_term.get({__MODULE__, :pid}, nil),
            do: send(pid, {:stub_cmd, uid, values})

          :ok

        error ->
          error
      end
    end
  end

  setup do
    :persistent_term.put({StubIntegration, :pid}, self())
    :persistent_term.put({StubIntegration, :reply}, :ok)
    Home.register_entry(@entry, StubIntegration)

    on_exit(fn ->
      :persistent_term.erase({StubIntegration, :pid})
      :persistent_term.erase({StubIntegration, :reply})
      Home.remove_entry(@entry)
    end)

    uid = "ctrl-#{System.unique_integer([:positive])}"

    Home.announce(@entry, %{
      uid: uid,
      name: "Smart Device",
      capabilities: [
        %{key: "on", kind: "on"},
        %{key: "thermostat_mode", kind: "thermostat_mode"},
        %{key: "target_temperature", kind: "target_temperature"},
        %{key: "button", kind: "button"}
      ]
    })

    Home.available(@entry, uid, true)
    %{id: id} = Enum.find(Home.devices(), &(&1.uid == uid))
    %{id: id, uid: uid}
  end

  test "renders toggle control, aims optimistically, confirms on report, and shows failures", %{
    conn: conn,
    id: id,
    uid: uid
  } do
    Home.report(@entry, uid, %{"on" => false})
    {:ok, view, _html} = live(conn, ~p"/devices/#{id}")

    assert has_element?(view, "##{id}-on-text", "Off")
    assert has_element?(view, "##{id}-on-toggle[role='switch'][aria-checked='false']")

    view |> element("##{id}-on-toggle") |> render_click()
    assert_receive {:stub_cmd, ^uid, %{"on" => true}}
    assert has_element?(view, "##{id}-on-text", "Off, going to On")
    assert has_element?(view, "##{id}-on-toggle[aria-checked='true']")

    Home.report(@entry, uid, %{"on" => true})
    assert has_element?(view, "##{id}-on-text", "On")
    refute has_element?(view, "##{id}-on-text", "going to")

    :persistent_term.put({StubIntegration, :reply}, {:error, :unavailable})
    view |> element("##{id}-on-toggle") |> render_click()
    assert render_async(view) =~ "Not set: it cannot be reached."
    assert has_element?(view, "##{id}-on-toggle[aria-checked='true']")
  end

  test "renders select control with translated labels and dispatches command", %{
    conn: conn,
    id: id,
    uid: uid
  } do
    Home.report(@entry, uid, %{"thermostat_mode" => "heat"})
    {:ok, view, _html} = live(conn, ~p"/devices/#{id}")

    assert has_element?(view, "##{id}-thermostat_mode-text", "Thermostat mode Heat")
    assert has_element?(view, "##{id}-thermostat_mode-select option[value='heat']", "Heat")
    assert has_element?(view, "##{id}-thermostat_mode-select option[value='cool']", "Cool")

    view |> form("##{id}-thermostat_mode-form", value: "cool") |> render_change()
    assert_receive {:stub_cmd, ^uid, %{"thermostat_mode" => "cool"}}

    assert has_element?(
             view,
             "##{id}-thermostat_mode-text",
             "Thermostat mode Heat, going to Cool"
           )

    Home.report(@entry, uid, %{"thermostat_mode" => "cool"})
    assert has_element?(view, "##{id}-thermostat_mode-text", "Thermostat mode Cool")
    refute has_element?(view, "##{id}-thermostat_mode-text", "going to")
  end

  test "renders non-ratio slider with scale 1 and °C unit", %{conn: conn, id: id, uid: uid} do
    Home.report(@entry, uid, %{"target_temperature" => 20.0})
    {:ok, view, _html} = live(conn, ~p"/devices/#{id}")

    assert has_element?(view, "##{id}-target_temperature-text", "Target temperature 20.0 °C")

    assert has_element?(
             view,
             "##{id}-target_temperature-slider[data-scale='1'][data-unit='°C']"
           )
  end

  test "shows button event label on device page and excludes button from rule conditions", %{
    conn: conn,
    id: id,
    uid: uid
  } do
    Home.report(@entry, uid, %{"button" => "press"})
    {:ok, device_view, _html} = live(conn, ~p"/devices/#{id}")
    assert has_element?(device_view, "#value-button", "Pressed")

    {:ok, rule_view, _html} = live(conn, ~p"/rules/new")
    refute has_element?(rule_view, "select option[value='#{id}/button']")
    assert has_element?(rule_view, "select option[value='#{id}/on']")
    assert has_element?(rule_view, "select option[value='#{id}/thermostat_mode']")
  end
end
