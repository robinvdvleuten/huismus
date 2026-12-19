defmodule HuismusWeb.IthoLive do
  @moduledoc """
  Shows what the Itho add-on reports and sends it commands.
  """
  use HuismusWeb, :live_view

  alias Huismus.Itho
  alias Huismus.Matter
  alias Huismus.Matter.Sensors

  @presets [{"Low", 64}, {"Medium", 128}, {"High", 192}, {"Max", 255}]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Itho.subscribe()
      Sensors.subscribe()
    end

    {:ok,
     assign(socket,
       itho: Itho.get(),
       sensors: Sensors.readings(),
       device: Matter.device(),
       matter_busy: false,
       unpair_failed: false,
       presets: @presets,
       command: ""
     )}
  end

  @impl true
  def handle_info({:itho, itho}, socket), do: {:noreply, assign(socket, itho: itho)}
  def handle_info({:sensors, sensors}, socket), do: {:noreply, assign(socket, sensors: sensors)}

  @impl true
  def handle_event("speed", %{"speed" => speed}, socket) do
    case Integer.parse(speed) do
      {speed, ""} when speed in 0..255 -> {:noreply, send_command(socket, %{"speed" => speed})}
      _ -> {:noreply, put_flash(socket, :error, "The speed must be a number from 0 to 255.")}
    end
  end

  def handle_event("command", %{"command" => command}, socket) do
    case JSON.decode(command) do
      {:ok, map} when is_map(map) ->
        {:noreply, socket |> assign(command: command) |> send_command(map)}

      _ ->
        {:noreply,
         socket
         |> assign(command: command)
         |> put_flash(:error, ~s|Enter a JSON object, such as {"speed": 120}.|)}
    end
  end

  def handle_event("pair", %{"setup_code" => code}, socket) do
    {:noreply,
     socket
     |> clear_flash()
     |> assign(matter_busy: true)
     |> start_async(:pair, fn -> Matter.pair(String.replace(code, ~r/[\s-]/, "")) end)}
  end

  def handle_event("unpair", params, socket) do
    force = params["force"] == "true"

    {:noreply,
     socket
     |> clear_flash()
     |> assign(matter_busy: true)
     |> start_async(:unpair, fn -> Matter.unpair(force: force) end)}
  end

  @impl true
  def handle_async(:pair, result, socket) do
    socket = assign(socket, matter_busy: false, device: Matter.device())

    case result do
      {:ok, :ok} ->
        {:noreply, put_flash(socket, :info, "Paired.")}

      {:ok, {:error, reason}} ->
        {:noreply, put_flash(socket, :error, pair_error(reason))}

      {:exit, reason} ->
        {:noreply, put_flash(socket, :error, "Pairing failed: #{inspect(reason)}")}
    end
  end

  def handle_async(:unpair, result, socket) do
    socket = assign(socket, matter_busy: false, device: Matter.device())

    case result do
      {:ok, :ok} ->
        {:noreply,
         socket
         |> assign(unpair_failed: false, sensors: Sensors.readings())
         |> put_flash(:info, "Unpaired.")}

      failed ->
        reason = with {:ok, {:error, reason}} <- failed, do: reason

        {:noreply,
         socket
         |> assign(unpair_failed: true)
         |> put_flash(:error, "Could not reach the device to unpair: #{inspect(reason)}")}
    end
  end

  defp pair_error(:invalid_setup_code), do: "That is not a valid 11-digit setup code."
  defp pair_error(:not_found), do: "No device in pairing mode found for that code."
  defp pair_error(:confirmation_failed), do: "The device refused the code."
  defp pair_error(:already_paired), do: "Huismus already has a paired device."
  defp pair_error(reason), do: "Pairing failed: #{inspect(reason)}"

  defp send_command(socket, command) do
    case Itho.command(command) do
      :ok -> put_flash(socket, :info, "Sent #{JSON.encode!(command)}")
      {:error, :offline} -> put_flash(socket, :error, "The add-on is not connected.")
      {:error, :too_long} -> put_flash(socket, :error, "The add-on takes at most 1023 bytes.")
      {:error, reason} -> put_flash(socket, :error, "Not sent: #{inspect(reason)}")
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header>
        Itho {@itho.device["itho_devtype"]}
        <:actions>
          <span id="online" class={["badge", online_class(@itho.online)]}>
            {online_label(@itho.online)}
          </span>
        </:actions>
      </.header>

      <section class="space-y-3">
        <h2 class="font-semibold">
          Speed <span id="speed" class="font-mono">{@itho.state || "–"}</span>
          <span class="text-base-content/70">/ 255</span>
        </h2>
        <div class="flex flex-wrap gap-2">
          <.button
            :for={{label, speed} <- @presets}
            phx-click="speed"
            phx-value-speed={speed}
          >
            {label} · {speed}
          </.button>
        </div>
        <form id="speed-form" phx-submit="speed" class="flex items-center gap-3">
          <input
            type="range"
            name="speed"
            min="0"
            max="255"
            value={@itho.state || 0}
            class="range flex-1"
            aria-label="Speed"
          />
          <.button variant="primary">Set speed</.button>
        </form>
      </section>

      <section class="space-y-3 pt-6">
        <h2 class="font-semibold">Command</h2>
        <form id="command-form" phx-submit="command" class="space-y-2">
          <.input
            type="textarea"
            name="command"
            value={@command}
            placeholder={~s|{"speed": 150, "timer": 15}|}
            aria-label="Command as JSON"
            class="textarea w-full font-mono"
          />
          <.button variant="primary">Send to itho/cmd</.button>
        </form>
      </section>

      <section class="pt-6">
        <h2 class="font-semibold">Readings</h2>
        <p :if={@itho.status == %{}} class="text-sm text-base-content/70">
          Waiting for the add-on, it reports every 10 seconds.
        </p>
        <.list>
          <:item :for={{name, value} <- readings(@itho.status)} title={name}>{value}</:item>
        </.list>
      </section>

      <section class="pt-6">
        <h2 class="font-semibold">Devices</h2>
        <p :if={@sensors == %{}} class="text-sm text-base-content/70">
          No Matter devices connected.
        </p>
        <.list>
          <:item
            :for={{endpoint, device} <- Enum.sort(@sensors)}
            title={"#{device.name || "Endpoint"} (#{endpoint})"}
          >
            <span class="flex flex-wrap gap-x-3">
              <span
                :for={{key, value} <- device_readings(device)}
                id={"#{key}-#{endpoint}"}
              >
                {format_reading(key, value)}
              </span>
            </span>
          </:item>
        </.list>
      </section>

      <section id="matter" class="space-y-3 pt-6">
        <h2 class="font-semibold">Matter</h2>
        <form :if={!@device} id="pair-form" phx-submit="pair" class="flex gap-2">
          <input
            type="text"
            name="setup_code"
            inputmode="numeric"
            autocomplete="off"
            placeholder="1234-567-8901"
            aria-label="Setup code"
            class="input flex-1"
            required
          />
          <.button variant="primary" disabled={@matter_busy}>
            {if @matter_busy, do: "Pairing…", else: "Pair"}
          </.button>
        </form>
        <div :if={@device} class="flex items-center gap-2">
          <span class="flex-1 text-sm">Paired as node {@device.node_id}.</span>
          <.button
            :if={@unpair_failed}
            phx-click="unpair"
            phx-value-force="true"
            data-confirm="Forget the device without telling it? Remove Huismus in the device's own app afterwards."
            disabled={@matter_busy}
          >
            Forget
          </.button>
          <.button id="unpair" phx-click="unpair" disabled={@matter_busy}>Unpair</.button>
        </div>
      </section>

      <section class="pt-6">
        <h2 class="font-semibold">Messages</h2>
        <.table id="messages" rows={@itho.log}>
          <:col :let={message} label="Time">
            {Calendar.strftime(message.at, "%H:%M:%S")}
          </:col>
          <:col :let={message} label="Topic">{message.topic}</:col>
          <:col :let={message} label="Payload">
            <span class="font-mono text-xs break-all">{printable(message.payload)}</span>
          </:col>
        </.table>
      </section>
    </Layouts.app>
    """
  end

  # The add-on reports every field its firmware knows, also the ones this model lacks.
  defp readings(status) do
    status
    |> Enum.reject(fn {_name, value} -> value == "not available" end)
    |> Enum.sort()
  end

  @reading_order [:temperature, :humidity, :smoke, :position, :battery]

  defp device_readings(device),
    do: for(key <- @reading_order, Map.has_key?(device, key), do: {key, device[key]})

  defp format_reading(_key, nil), do: "–"
  defp format_reading(:temperature, celsius), do: "#{decimal(celsius)} °C"
  defp format_reading(:humidity, percent), do: "#{decimal(percent)} %"
  defp format_reading(:position, percent), do: "#{round(percent)} % closed"
  defp format_reading(:battery, percent), do: "Battery #{percent} %"
  defp format_reading(:smoke, :normal), do: "No smoke"
  defp format_reading(:smoke, :smoke), do: "Smoke!"
  defp format_reading(:smoke, :co), do: "Carbon monoxide!"
  defp format_reading(:smoke, :smoke_elsewhere), do: "Smoke at another alarm!"
  defp format_reading(:smoke, :co_elsewhere), do: "Carbon monoxide at another alarm!"
  defp format_reading(:smoke, :battery_low), do: "Battery low"
  defp format_reading(:smoke, :testing), do: "Testing"
  defp format_reading(:smoke, :hardware_fault), do: "Hardware fault"
  defp format_reading(:smoke, :end_of_service), do: "Replace the alarm"
  defp format_reading(:smoke, :unknown), do: "Unknown state"

  defp decimal(number), do: :erlang.float_to_binary(number, decimals: 1)

  defp online_label(true), do: "Online"
  defp online_label(false), do: "Offline"
  defp online_label(nil), do: "Not seen yet"

  defp online_class(true), do: "badge-success"
  defp online_class(false), do: "badge-error"
  defp online_class(nil), do: "badge-ghost"

  defp printable(payload),
    do: if(String.printable?(payload), do: payload, else: inspect(payload))
end
