defmodule HuismusWeb.ControlComponent do
  @moduledoc """
  What a device has for one capability that can be set, with a slider to set
  it. Until the device reports what was asked, both are shown: "45 % open,
  going to 70 %".
  """
  use HuismusWeb, :live_component

  alias Huismus.{Home, Rules}
  alias HuismusWeb.Capability

  # A shade takes half a minute.
  @patience_ms 60_000

  @impl true
  def mount(socket), do: {:ok, assign(socket, aim: nil, failure: nil)}

  @impl true
  def update(%{late: at}, socket) do
    case socket.assigns.aim do
      %{at: ^at, value: value} ->
        text =
          gettext("It did not get to %{value}.",
            value: Capability.format(socket.assigns.capability.kind, value)
          )

        {:ok, assign(socket, aim: nil, failure: text)}

      _done ->
        {:ok, socket}
    end
  end

  def update(assigns, socket) do
    socket = assign(socket, assigns)
    {:ok, if(there?(socket.assigns), do: assign(socket, aim: nil), else: socket)}
  end

  defp there?(%{aim: nil}), do: false

  defp there?(%{aim: aim, device: device, capability: %{key: key, kind: kind, state: state}}) do
    reported? = state.last_reported && DateTime.after?(state.last_reported, aim.at)

    # What it had already it may not report again.
    Capability.format(kind, state.value) == Capability.format(kind, aim.value) or
      (reported? && Rules.has?(device, %{key => aim.value}))
  end

  @impl true
  def handle_event("set", %{"value" => raw}, socket) do
    %{device: device, capability: %{key: key}, myself: myself} = socket.assigns

    case Float.parse(raw) do
      {value, ""} ->
        at = DateTime.utc_now()
        send_update_after(myself, %{late: at}, @patience_ms)

        # Apart from the page, so a device that is slow to answer never holds it up.
        {:noreply,
         socket
         |> assign(aim: %{value: value, at: at}, failure: nil)
         |> start_async(:set, fn -> Home.command(device.id, %{key => value}) end)}

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:set, {:ok, :ok}, socket), do: {:noreply, socket}

  def handle_async(:set, failed, socket) do
    reason = with {:ok, {:error, reason}} <- failed, do: reason
    {:noreply, assign(socket, aim: nil, failure: failure(reason))}
  end

  defp failure(:unavailable), do: gettext("Not set: it cannot be reached.")
  defp failure(:timeout), do: gettext("Not set: it did not answer.")
  defp failure(:out_of_range), do: gettext("Not set: that value is out of range.")
  defp failure(reason), do: gettext("Not set: %{reason}", reason: inspect(reason))

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns,
        value: if(assigns.aim, do: assigns.aim.value, else: known(assigns)),
        reachable?: Home.reachable?(assigns.device)
      )

    ~H"""
    <div id={@id} class="space-y-2">
      <p :if={@reachable?} id={"#{@id}-text"}>
        {if @aim,
          do:
            gettext("%{now}, going to %{aim}",
              now: Capability.text(@capability.kind, @capability.state.value),
              aim: Capability.format(@capability.kind, @aim.value)
            ),
          else: Capability.text(@capability.kind, @capability.state.value)}
        <.icon :if={@aim} name="hero-arrow-path-micro" class="size-4 motion-safe:animate-spin" />
        <span :if={!@aim && @by} class="text-base-content/70">· {@by}</span>
      </p>
      <p :if={@failure} role="alert" class="flex items-center gap-2">
        <.icon name="hero-exclamation-triangle-mini" class="size-4 flex-none text-warning" />
        {@failure}
      </p>
      <form id={"#{@id}-form"} phx-change="set" phx-target={@myself} class="[&_.fieldset]:mb-0">
        <.input
          id={"#{@id}-slider"}
          name="value"
          value={@value}
          data-value={@value}
          type="range"
          min={@capability.kind.min}
          max={@capability.kind.max}
          step={@capability.kind.step || 0.01}
          disabled={!@reachable?}
          phx-debounce="300"
          phx-hook=".Slider"
          class={
            [
              "range w-full",
              # Unknown: an empty track, not a thumb halfway that reads as 50 %.
              @value == nil &&
                "[--range-fill:0] [&::-moz-range-thumb]:opacity-0 [&::-webkit-slider-thumb]:opacity-0"
            ]
          }
          aria-label={Capability.name(@capability.kind)}
          aria-valuetext={
            if @value == nil,
              do: gettext("Unknown"),
              else: Capability.format(@capability.kind, @value)
          }
        />
      </form>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Slider">
        // LiveView leaves an input that has the focus alone, so without this a
        // slider that was just moved would not follow the device.
        export default {
          mounted() {
            this.shown = this.el.dataset.value
            this.el.addEventListener("pointerdown", () => this.held = true)
            this.el.addEventListener("pointerup", () => this.held = false)
            this.el.addEventListener("pointercancel", () => this.held = false)
          },
          updated() {
            const value = this.el.dataset.value
            if (value !== this.shown && !this.held) this.el.value = value ?? ""
            this.shown = value
          }
        }
      </script>
    </div>
    """
  end

  defp known(%{device: device, capability: capability}),
    do: if(Home.reachable?(device), do: capability.state.value)
end
