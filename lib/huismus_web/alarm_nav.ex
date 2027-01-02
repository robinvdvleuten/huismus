defmodule HuismusWeb.AlarmNav do
  @moduledoc """
  LiveView `on_mount` hook keeping `@active_alarms` up to date across pages
  so active safety alarms (smoke, water leak) remain visible while navigating.
  """
  import Phoenix.Component, only: [assign: 3]
  import Phoenix.LiveView, only: [attach_hook: 4, connected?: 1]

  alias Huismus.Home
  alias HuismusWeb.Attention

  @home_events [
    :state_changed,
    :availability_changed,
    :device_updated,
    :device_status_changed
  ]

  def on_mount(:default, _params, _session, socket) do
    if connected?(socket), do: Home.subscribe()

    socket =
      socket
      |> assign(:active_alarms, Attention.active_alarms(Home.devices()))
      |> attach_hook(:alarm_nav, :handle_info, &handle_home_event/2)

    {:cont, socket}
  end

  defp handle_home_event({event, _payload}, socket) when event in @home_events do
    {:cont, assign(socket, :active_alarms, Attention.active_alarms(Home.devices()))}
  end

  defp handle_home_event(_message, socket), do: {:cont, socket}
end
