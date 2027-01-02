defmodule HuismusWeb.MqttLive do
  @moduledoc """
  The MQTT Discovery integration's section of the integrations page: broker
  port, connected clients, discovered devices, and when a message last arrived.
  """
  use HuismusWeb, :live_view

  alias Huismus.Mqtt
  alias HuismusWeb.Clock

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Mqtt.subscribe()
    {:ok, assign(socket, status: Mqtt.status())}
  end

  @impl true
  def handle_info({:mqtt, status}, socket), do: {:noreply, assign(socket, status: status)}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-3 text-sm">
      <span id="mqtt-status" class="badge badge-success">
        {gettext("Listening on port %{port}", port: @status.port)}
      </span>
      <span id="mqtt-clients" class="text-base-content/70">
        {ngettext("%{count} client", "%{count} clients", @status.clients)}
      </span>
      <span id="mqtt-devices" class="text-base-content/70">
        {ngettext("%{count} device", "%{count} devices", @status.devices)}
      </span>
      <span :if={@status.last_seen} id="mqtt-last-seen" class="text-base-content/70">
        {gettext("Last message at %{time}", time: Clock.local_seconds(@status.last_seen))}
      </span>
      <span :if={!@status.last_seen} class="text-base-content/70">
        {gettext("Point Zigbee2MQTT, Tasmota, Shelly or ESPHome at Huismus's MQTT broker.")}
      </span>
    </div>
    """
  end
end
