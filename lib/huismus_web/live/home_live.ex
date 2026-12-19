defmodule HuismusWeb.HomeLive do
  @moduledoc """
  Shows every device in `Huismus.Home`, with a control for each capability
  that can be set, followed by each integration's own section.
  """
  use HuismusWeb, :live_view

  alias Huismus.{Home, Integration}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Home.subscribe()

    sections =
      for integration <- Integration.all(),
          manifest = integration.manifest(),
          manifest.section,
          do: %{id: manifest.id, module: manifest.section}

    {:ok, assign(socket, devices: devices(), sections: sections)}
  end

  @impl true
  def handle_info({event, _change}, socket)
      when event in [
             :state_changed,
             :availability_changed,
             :device_updated,
             :device_status_changed
           ],
      do: {:noreply, assign(socket, devices: devices())}

  @impl true
  def handle_event("set", %{"device" => id} = params, socket) do
    # One form per capability: its one other field is the capability.
    [{key, raw}] = params |> Map.drop(["device", "_target"]) |> Map.to_list()

    with {value, ""} <- Float.parse(raw),
         :ok <- Home.command(id, %{key => value}) do
      {:noreply, clear_flash(socket)}
    else
      {:error, reason} -> {:noreply, put_flash(socket, :error, command_error(reason))}
      _ -> {:noreply, put_flash(socket, :error, gettext("Enter a number."))}
    end
  end

  defp command_error(:unavailable), do: gettext("The device cannot be reached.")
  defp command_error(:offline), do: gettext("The device cannot be reached.")
  defp command_error(:out_of_range), do: gettext("That value is out of range.")
  defp command_error(reason), do: gettext("Not set: %{reason}", reason: inspect(reason))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <section>
        <h2 class="font-semibold">{gettext("Devices")}</h2>
        <p :if={@devices == []} class="text-sm text-base-content/70">
          {gettext("No devices yet.")}
        </p>
        <.list>
          <:item :for={device <- @devices} title={device.name || gettext("Unnamed device")}>
            <div class="space-y-2">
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
                  {Gettext.gettext(Huismus.Gettext, capability.kind.name)}: {format(
                    capability.kind,
                    capability.state && capability.state.value
                  )}
                </span>
              </span>
              <form
                :for={capability <- Enum.filter(device.capabilities, &slider?/1)}
                id={"#{device.id}-#{capability.key}-form"}
                phx-change="set"
              >
                <input type="hidden" name="device" value={device.id} />
                <input
                  type="range"
                  name={capability.key}
                  min={capability[:min] || capability.kind.min}
                  max={capability[:max] || capability.kind.max}
                  step={capability[:step] || capability.kind.step || 0.01}
                  value={capability.state && capability.state.value}
                  phx-debounce="300"
                  class="range w-full"
                  aria-label={Gettext.gettext(Huismus.Gettext, capability.kind.name)}
                />
              </form>
            </div>
          </:item>
        </.list>
      </section>

      <div :for={section <- @sections} class="pt-6">
        {live_render(@socket, section.module, id: section.id)}
      </div>
    </Layouts.app>
    """
  end

  # The hubs first, then the devices behind them.
  defp devices, do: Enum.sort_by(Home.devices(), &{&1.via != nil, &1.name, &1.id})

  defp slider?(capability), do: capability.kind.ui == :slider and Home.settable?(capability)

  defp format(_kind, nil), do: "–"
  defp format(%{type: :boolean}, true), do: gettext("yes")
  defp format(%{type: :boolean}, false), do: gettext("no")
  defp format(%{unit: :ratio} = kind, value), do: number(value * 100, kind.decimals) <> " %"
  defp format(%{unit: :celsius} = kind, value), do: number(value, kind.decimals) <> " °C"
  defp format(%{unit: :rpm} = kind, value), do: number(value, kind.decimals) <> " rpm"
  defp format(%{type: :number} = kind, value), do: number(value, kind.decimals)
  defp format(_kind, value), do: to_string(value)

  defp number(value, decimals) when decimals in [nil, 0], do: Integer.to_string(round(value))
  defp number(value, decimals), do: :erlang.float_to_binary(value / 1, decimals: decimals)
end
