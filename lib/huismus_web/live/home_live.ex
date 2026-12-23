defmodule HuismusWeb.HomeLive do
  @moduledoc """
  Shows every device in `Huismus.Home` by area, with a control for each
  capability that can be set.
  """
  use HuismusWeb, :live_view

  alias Huismus.Home
  alias HuismusWeb.Capability

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Home.subscribe()
    {:ok, load(socket)}
  end

  @impl true
  def handle_info(_home_event, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("set", %{"device" => id, "key" => key, "value" => raw}, socket) do
    case Float.parse(raw) do
      # Apart from the page, so a device that is slow to answer never holds it up.
      {value, ""} ->
        {:noreply,
         start_async(socket, {:set, id, key}, fn -> Home.command(id, %{key => value}) end)}

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Enter a number."))}
    end
  end

  @impl true
  def handle_async({:set, _id, _key}, {:ok, :ok}, socket), do: {:noreply, clear_flash(socket)}

  def handle_async({:set, _id, _key}, failed, socket) do
    reason = with {:ok, {:error, reason}} <- failed, do: reason
    {:noreply, put_flash(socket, :error, command_error(reason))}
  end

  defp unknown?(capability), do: is_nil(capability.state && capability.state.value)

  defp slider_form(device, capability) do
    value = capability.state && capability.state.value

    to_form(%{"device" => device.id, "key" => capability.key, "value" => value},
      id: "#{device.id}-#{capability.key}"
    )
  end

  defp command_error(:unavailable), do: gettext("The device cannot be reached.")
  defp command_error(:out_of_range), do: gettext("That value is out of range.")
  defp command_error(reason), do: gettext("Not set: %{reason}", reason: inspect(reason))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <p :if={@groups == []} class="text-sm text-base-content/70">
        {gettext("No devices yet.")}
        <.link navigate={~p"/integrations"} class="link">{gettext("Add one under Integrations.")}</.link>
      </p>
      <section :for={{area, devices} <- @groups} id={"area-#{if area, do: area.id, else: "none"}"}>
        <div class="flex items-center justify-between gap-4">
          <h2 class="font-semibold">{heading(area, @groups)}</h2>
          <.edit_link :if={area} navigate={~p"/areas/#{area.id}"} name={area.name} />
        </div>
        <p :if={devices == []} class="text-sm text-base-content/70">
          {gettext("No devices here.")}
        </p>
        <.list>
          <:item :for={device <- devices} title={Capability.device_name(device)}>
            <div class="space-y-2">
              <div class="flex items-start justify-between gap-4">
                <span class="flex flex-wrap items-center gap-x-3">
                  <span :if={device.status == :missing} class="badge badge-warning">
                    {gettext("Missing")}
                  </span>
                  <span :if={!device.available} class="badge badge-error">
                    {gettext("Unreachable")}
                  </span>
                  <span
                    :for={capability <- device.capabilities}
                    id={"#{device.id}-#{capability.key}"}
                    class={capability.kind.category == :diagnostic && "text-base-content/70"}
                  >
                    {Capability.name(capability.kind)}: {Capability.format(
                      capability.kind,
                      capability.state && capability.state.value
                    )}
                  </span>
                </span>
                <.edit_link
                  navigate={~p"/devices/#{device.id}"}
                  name={Capability.device_name(device)}
                />
              </div>
              <.form
                :let={f}
                :for={capability <- Enum.filter(device.capabilities, &slider?/1)}
                for={slider_form(device, capability)}
                id={"#{device.id}-#{capability.key}-form"}
                phx-change="set"
              >
                <.input field={f[:device]} type="hidden" />
                <.input field={f[:key]} type="hidden" />
                <.input
                  field={f[:value]}
                  type="range"
                  min={capability.kind.min}
                  max={capability.kind.max}
                  step={capability.kind.step || 0.01}
                  phx-debounce="300"
                  class={
                    [
                      "range w-full",
                      # Unknown: an empty track, not a thumb halfway that reads as 50 %.
                      unknown?(capability) &&
                        "[--range-fill:0] [&::-moz-range-thumb]:opacity-0 [&::-webkit-slider-thumb]:opacity-0"
                    ]
                  }
                  aria-label={Capability.name(capability.kind)}
                  aria-valuetext={unknown?(capability) && gettext("Unknown")}
                />
              </.form>
            </div>
          </:item>
        </.list>
      </section>
    </Layouts.app>
    """
  end

  attr :navigate, :string, required: true
  attr :name, :string, required: true

  defp edit_link(assigns) do
    ~H"""
    <.link
      navigate={@navigate}
      class="btn btn-sm btn-ghost btn-square flex-none"
      aria-label={gettext("Change %{name}", name: @name)}
    >
      <.icon name="hero-pencil-square" class="size-4" />
    </.link>
    """
  end

  # Every area with its devices, and last the devices without an area. In each
  # the hubs come first, then the devices behind them.
  defp load(socket) do
    devices =
      Home.devices()
      |> Enum.sort_by(&{&1.via != nil, &1.name, &1.id})
      |> Enum.group_by(&(&1.area && &1.area.id))

    groups = for area <- Home.areas(), do: {area, devices[area.id] || []}
    groups = if devices[nil], do: groups ++ [{nil, devices[nil]}], else: groups
    assign(socket, groups: groups)
  end

  defp heading(nil, [_only]), do: gettext("Devices")
  defp heading(nil, _groups), do: gettext("No area")
  defp heading(area, _groups), do: area.name

  defp slider?(capability), do: capability.kind.ui == :slider and capability.kind.settable
end
