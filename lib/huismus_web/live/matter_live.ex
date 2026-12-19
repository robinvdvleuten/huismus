defmodule HuismusWeb.MatterLive do
  @moduledoc """
  The Matter integration's section of the integrations page: pairing and
  unpairing.
  """
  use HuismusWeb, :live_view

  alias Huismus.Matter

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       device: Matter.device(),
       busy: false,
       unpair_failed: false,
       form: to_form(%{"setup_code" => ""})
     )}
  end

  @impl true
  def handle_event("pair", %{"setup_code" => code}, socket) do
    {:noreply,
     socket
     |> clear_flash()
     |> assign(busy: true)
     |> start_async(:pair, fn -> Matter.pair(code) end)}
  end

  def handle_event("unpair", _params, socket), do: {:noreply, unpair(socket, &Matter.unpair/0)}
  def handle_event("forget", _params, socket), do: {:noreply, unpair(socket, &Matter.forget/0)}

  defp unpair(socket, unpair) do
    socket
    |> clear_flash()
    |> assign(busy: true)
    |> start_async(:unpair, unpair)
  end

  @impl true
  def handle_async(:pair, result, socket) do
    socket = assign(socket, busy: false, device: Matter.device())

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
    socket = assign(socket, busy: false, device: Matter.device())

    case result do
      {:ok, :ok} ->
        {:noreply, socket |> assign(unpair_failed: false) |> put_flash(:info, "Unpaired.")}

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

  @impl true
  def render(assigns) do
    ~H"""
    <section class="space-y-3">
      <.flash kind={:info} flash={@flash} id="matter-flash-info" />
      <.flash kind={:error} flash={@flash} id="matter-flash-error" />
      <.form :if={!@device} for={@form} id="pair-form" phx-submit="pair" class="flex gap-2">
        <div class="flex-1">
          <.input
            field={@form[:setup_code]}
            inputmode="numeric"
            autocomplete="off"
            placeholder="1234-567-8901"
            aria-label="Setup code"
            required
          />
        </div>
        <.button variant="primary" disabled={@busy}>
          {if @busy, do: "Pairing…", else: "Pair"}
        </.button>
      </.form>
      <div :if={@device} class="flex items-center gap-2">
        <span class="flex-1 text-sm">Paired as node {@device.node_id}.</span>
        <.button
          :if={@unpair_failed}
          phx-click="forget"
          data-confirm="Forget the device without telling it? Remove Huismus in the device's own app afterwards."
          disabled={@busy}
        >
          Forget
        </.button>
        <.button id="unpair" phx-click="unpair" disabled={@busy}>Unpair</.button>
      </div>
    </section>
    """
  end
end
