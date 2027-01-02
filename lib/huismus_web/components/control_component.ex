defmodule HuismusWeb.ControlComponent do
  @moduledoc """
  What a device has for one capability that can be set, with a slider, toggle
  or select to set it. Until the device reports what was asked, both are shown:
  "45 % open, going to 70 %" or "Off, going to On".
  """
  use HuismusWeb, :live_component

  alias Huismus.Home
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
            value: Capability.words(socket.assigns.capability.kind, value)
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
    Capability.words(kind, state.value) == Capability.words(kind, aim.value) or
      (reported? && Home.matches?(device, %{key => aim.value}))
  end

  @impl true
  def handle_event("set", %{"value" => raw}, socket) do
    case parse_command_value(socket.assigns.capability.kind, raw) do
      {:ok, value} -> {:noreply, send_command(socket, value)}
      :error -> {:noreply, socket}
    end
  end

  def handle_event("toggle", _params, socket) do
    current =
      case socket.assigns.aim do
        %{value: value} -> value
        nil -> socket.assigns.capability.state.value
      end

    {:noreply, send_command(socket, current != true)}
  end

  defp send_command(socket, value) do
    %{device: device, capability: %{key: key}, myself: myself} = socket.assigns
    at = DateTime.utc_now()
    send_update_after(myself, %{late: at}, @patience_ms)

    # Apart from the page, so a device that is slow to answer never holds it up.
    socket
    |> assign(aim: %{value: value, at: at}, failure: nil)
    |> start_async(:set, fn -> Home.command(device.id, %{key => value}) end)
  end

  defp parse_command_value(%{type: :number}, raw) do
    case Float.parse(raw) do
      {value, ""} -> {:ok, value}
      _ -> :error
    end
  end

  defp parse_command_value(%{type: :boolean}, "true"), do: {:ok, true}
  defp parse_command_value(%{type: :boolean}, "false"), do: {:ok, false}

  defp parse_command_value(%{type: :enum, values: values}, raw) when is_list(values),
    do: if(raw in values, do: {:ok, raw}, else: :error)

  defp parse_command_value(_kind, _raw), do: :error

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
      <div class={[
        @capability.kind.ui == :toggle && "flex items-center justify-between gap-3"
      ]}>
        <p :if={@reachable?} id={"#{@id}-text"}>
          {if @aim,
            do:
              gettext("%{now}, going to %{aim}",
                now: Capability.text(@capability.kind, @capability.state.value),
                aim: Capability.words(@capability.kind, @aim.value)
              ),
            else: Capability.text(@capability.kind, @capability.state.value)}
          <.icon :if={@aim} name="hero-arrow-path-micro" class="size-4 motion-safe:animate-spin" />
          <span :if={!@aim && @by} class="text-base-content/70">· {@by}</span>
        </p>
        <span :if={!@reachable? && @capability.kind.ui == :toggle} class="text-base-content/70">
          {Capability.name(@capability.kind)}
        </span>
        <button
          :if={@capability.kind.ui == :toggle}
          id={"#{@id}-toggle"}
          type="button"
          role="switch"
          aria-checked={to_string(@value == true)}
          aria-label={Capability.name(@capability.kind)}
          phx-click="toggle"
          phx-target={@myself}
          disabled={!@reachable?}
          class={[
            "relative inline-flex h-6 w-11 flex-none cursor-pointer items-center rounded-full border-2 border-transparent transition-colors duration-150 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary disabled:cursor-not-allowed disabled:opacity-40",
            cond do
              @value == true -> "bg-primary"
              @value == false -> "bg-base-300"
              true -> "bg-base-200"
            end
          ]}
        >
          <span
            aria-hidden="true"
            class={[
              "pointer-events-none inline-block size-5 transform rounded-full bg-base-100 shadow-sm transition duration-150",
              if(@value == true, do: "translate-x-5", else: "translate-x-0"),
              @value == nil && "opacity-0"
            ]}
          />
        </button>
      </div>
      <p :if={@failure} role="alert" class="flex items-center gap-2">
        <.icon name="hero-exclamation-triangle-mini" class="size-4 flex-none text-warning" />
        {@failure}
      </p>
      <form
        :if={@capability.kind.ui == :select}
        id={"#{@id}-form"}
        phx-change="set"
        phx-target={@myself}
      >
        <select
          id={"#{@id}-select"}
          name="value"
          disabled={!@reachable?}
          class="select w-full appearance-none"
          aria-label={Capability.name(@capability.kind)}
        >
          <option :if={@value == nil} value="" disabled selected>{gettext("Unknown")}</option>
          <option
            :for={option <- @capability.kind.values}
            value={option}
            selected={@value == option}
          >
            {Capability.words(@capability.kind, option)}
          </option>
        </select>
      </form>
      <form
        :if={@capability.kind.ui == :slider}
        id={"#{@id}-form"}
        phx-change="set"
        phx-target={@myself}
        class="[&_.fieldset]:mb-0"
      >
        <div class="relative">
          <output
            id={"#{@id}-preview"}
            for={"#{@id}-slider"}
            phx-update="ignore"
            class="pointer-events-none absolute bottom-full z-10 mb-1.5 hidden -translate-x-1/2 rounded-full bg-base-content px-2 py-0.5 text-xs font-medium whitespace-nowrap text-base-100 tabular-nums shadow-sm"
          />
          <.input
            id={"#{@id}-slider"}
            name="value"
            value={@value}
            data-value={@value}
            data-scale={if @capability.kind.unit == :ratio, do: 100, else: 1}
            data-decimals={@capability.kind.decimals || 0}
            data-unit={Capability.unit(@capability.kind)}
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
        </div>
      </form>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".Slider">
        // LiveView leaves an input that has the focus alone, so without this a
        // slider that was just moved would not follow the device. Also shows a
        // live value preview above the thumb while sliding.
        export default {
          mounted() {
            this.shown = this.el.dataset.value
            this.preview = this.el.closest("form")?.querySelector("output")
            this.onRelease = () => {
              if (!this.held) return
              this.held = false
              this.hide()
            }

            this.el.addEventListener("pointerdown", () => {
              if (this.el.disabled) return
              this.held = true
              clearTimeout(this.hideTimer)
              if (this.shown != null && this.shown !== "") this.show()
            })
            this.el.addEventListener("input", () => {
              this.show()
              if (!this.held) {
                clearTimeout(this.hideTimer)
                this.hideTimer = setTimeout(() => this.hide(), 800)
              }
            })
            this.el.addEventListener("blur", () => {
              this.held = false
              this.hide()
            })
            window.addEventListener("pointerup", this.onRelease)
            window.addEventListener("pointercancel", this.onRelease)
          },
          updated() {
            const value = this.el.dataset.value
            if (value !== this.shown && !this.held) this.el.value = value ?? ""
            this.shown = value
          },
          destroyed() {
            clearTimeout(this.hideTimer)
            window.removeEventListener("pointerup", this.onRelease)
            window.removeEventListener("pointercancel", this.onRelease)
          },
          show() {
            if (!this.preview) return
            const text = this.format(this.el.value)
            if (!text) return
            this.el.setAttribute("aria-valuetext", text)
            this.preview.textContent = text
            this.preview.classList.remove("hidden")
            this.position()
          },
          hide() {
            clearTimeout(this.hideTimer)
            this.preview?.classList.add("hidden")
          },
          position() {
            const min = this.el.min === "" ? 0 : Number(this.el.min)
            const max = this.el.max === "" ? 1 : Number(this.el.max)
            const num = Number(this.el.value)
            const ratio = max > min ? Math.min(1, Math.max(0, (num - min) / (max - min))) : 0
            const width = this.el.offsetWidth
            const thumb = this.el.offsetHeight
            const center = thumb / 2 + ratio * (width - thumb)
            const half = this.preview.offsetWidth / 2
            const x = width <= this.preview.offsetWidth
              ? width / 2
              : Math.min(Math.max(center, half), width - half)
            this.preview.style.left = `${x}px`
          },
          format(raw) {
            const num = Number(raw)
            if (Number.isNaN(num)) return ""
            const scale = Number(this.el.dataset.scale || 1)
            const decimals = Number(this.el.dataset.decimals || 0)
            const unit = this.el.dataset.unit
            const text = (num * scale).toFixed(decimals)
            return unit ? `${text} ${unit}` : text
          }
        }
      </script>
    </div>
    """
  end

  defp known(%{device: device, capability: capability}),
    do: if(Home.reachable?(device), do: capability.state.value)
end
