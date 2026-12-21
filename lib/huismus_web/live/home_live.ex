defmodule HuismusWeb.HomeLive do
  @moduledoc """
  Shows every device in `Huismus.Home`, with a control for each capability
  that can be set.
  """
  use HuismusWeb, :live_view

  alias Huismus.Home

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Home.subscribe()
    {:ok, assign(socket, devices: devices())}
  end

  @impl true
  def handle_info(_home_event, socket), do: {:noreply, assign(socket, devices: devices())}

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
      <section>
        <h2 class="font-semibold">{gettext("Devices")}</h2>
        <p :if={@devices == []} class="text-sm text-base-content/70">
          {gettext("No devices yet.")}
          <.link navigate={~p"/integrations"} class="link">{gettext("Add one under Integrations.")}</.link>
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
                  {Gettext.gettext(HuismusWeb.Gettext, capability.kind.name)}: {format(
                    capability.kind,
                    capability.state && capability.state.value
                  )}
                </span>
              </span>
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
                  aria-label={Gettext.gettext(HuismusWeb.Gettext, capability.kind.name)}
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

  # The hubs first, then the devices behind them.
  defp devices, do: Enum.sort_by(Home.devices(), &{&1.via != nil, &1.name, &1.id})

  defp slider?(capability), do: capability.kind.ui == :slider and capability.kind.settable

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
