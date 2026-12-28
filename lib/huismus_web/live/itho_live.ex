defmodule HuismusWeb.IthoLive do
  @moduledoc """
  The Itho integration's section of the integrations page: whether the
  add-on is online, and when it last published.
  """
  use HuismusWeb, :live_view

  alias Huismus.Itho
  alias HuismusWeb.Clock

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Itho.subscribe()
    {:ok, assign(socket, itho: Itho.get())}
  end

  @impl true
  def handle_info({:itho, itho}, socket), do: {:noreply, assign(socket, itho: itho)}

  @impl true
  def render(assigns) do
    ~H"""
    <div class="flex flex-wrap items-center gap-3 text-sm">
      <span id="itho-online" class={["badge", online_class(@itho.online)]}>
        {online_label(@itho.online)}
      </span>
      <span :if={@itho.last_seen} id="itho-last-seen" class="text-base-content/70">
        {gettext("Last message at %{time}", time: Clock.local_seconds(@itho.last_seen))}
      </span>
      <span :if={!@itho.last_seen} class="text-base-content/70">
        {gettext("Point the add-on's MQTT settings at Huismus; see the README.")}
      </span>
    </div>
    """
  end

  defp online_label(true), do: gettext("Connected")
  defp online_label(false), do: gettext("Cannot be reached")
  defp online_label(nil), do: gettext("Not heard from yet")

  defp online_class(true), do: "badge-success"
  defp online_class(false), do: "badge-error"
  defp online_class(nil), do: "badge-ghost"
end
