defmodule HuismusWeb.IthoLive do
  @moduledoc """
  The Itho integration's section of the page: a box to send the add-on any
  command it takes, and the latest MQTT messages.
  """
  use HuismusWeb, :live_view

  alias Huismus.Itho

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Itho.subscribe()
    {:ok, assign(socket, itho: Itho.get(), command: ""), layout: false}
  end

  @impl true
  def handle_info({:itho, itho}, socket), do: {:noreply, assign(socket, itho: itho)}

  @impl true
  def handle_event("command", %{"command" => command}, socket) do
    socket = assign(socket, command: command)

    case JSON.decode(command) do
      {:ok, map} when is_map(map) ->
        {:noreply, send_command(socket, map)}

      _ ->
        {:noreply, put_flash(socket, :error, ~s|Enter a JSON object, such as {"speed": 120}.|)}
    end
  end

  defp send_command(socket, command) do
    case Itho.send_command(command) do
      :ok ->
        put_flash(socket, :info, "Sent #{JSON.encode!(command)}")

      {:error, :offline} ->
        put_flash(socket, :error, "The add-on is not connected.")

      {:error, {:too_long, max}} ->
        put_flash(socket, :error, "The add-on takes at most #{max} bytes.")

      {:error, reason} ->
        put_flash(socket, :error, "Not sent: #{inspect(reason)}")
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <section class="space-y-3">
      <h2 class="font-semibold">Itho add-on</h2>
      <.flash kind={:info} flash={@flash} id="itho-flash-info" />
      <.flash kind={:error} flash={@flash} id="itho-flash-error" />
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
      <.table id="messages" rows={@itho.log}>
        <:col :let={message} label="Time">
          {Calendar.strftime(message.at, "%H:%M:%S")}
        </:col>
        <:col :let={message} label="Topic">{message.topic}</:col>
        <:col :let={message} label="Payload">
          <span class="font-mono text-xs break-all">{Itho.printable(message.payload)}</span>
        </:col>
      </.table>
    </section>
    """
  end
end
