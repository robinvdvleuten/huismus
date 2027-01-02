defmodule HuismusWeb.IntegrationsLive do
  @moduledoc """
  Lists the integrations, each with the section its manifest names, such as
  Matter pairing or whether the Itho add-on is online.
  """
  use HuismusWeb, :live_view

  alias Huismus.Integration

  @sections %{
    "itho" => HuismusWeb.IthoLive,
    "mqtt" => HuismusWeb.MqttLive,
    "matter" => HuismusWeb.MatterLive
  }

  @impl true
  def mount(_params, _session, socket) do
    integrations =
      for integration <- Integration.all() do
        manifest = integration.manifest()
        Map.put(manifest, :section, Map.get(@sections, manifest.id))
      end

    {:ok, assign(socket, page_title: gettext("Integrations"), integrations: integrations)}
  end

  @impl true
  def handle_info(_event, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:integrations} active_alarms={@active_alarms}>
      <.header>{@page_title}</.header>
      <section :for={integration <- @integrations} class="space-y-3 pb-6">
        <h2 class="font-semibold">{integration.name}</h2>
        {if integration.section, do: live_render(@socket, integration.section, id: integration.id)}
      </section>
    </Layouts.app>
    """
  end
end
