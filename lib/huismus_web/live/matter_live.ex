defmodule HuismusWeb.MatterLive do
  @moduledoc """
  The Matter integration's section of the integrations page: pairing and
  unpairing a device, and the setup code of Huismus's own bridge until a
  controller such as Apple Home pairs with it.
  """
  use HuismusWeb, :live_view

  alias Huismus.Matter
  alias Huismus.Matter.Bridge

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Bridge.subscribe()

    {:ok,
     assign(socket,
       bridge: bridge(),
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
        {:noreply, put_flash(socket, :info, gettext("Paired."))}

      {:ok, {:error, reason}} ->
        {:noreply, put_flash(socket, :error, pair_error(reason))}

      {:exit, reason} ->
        {:noreply,
         put_flash(socket, :error, gettext("Pairing failed: %{reason}", reason: inspect(reason)))}
    end
  end

  def handle_async(:unpair, result, socket) do
    socket = assign(socket, busy: false, device: Matter.device())

    case result do
      {:ok, :ok} ->
        {:noreply,
         socket |> assign(unpair_failed: false) |> put_flash(:info, gettext("Unpaired."))}

      failed ->
        reason = with {:ok, {:error, reason}} <- failed, do: reason

        {:noreply,
         socket
         |> assign(unpair_failed: true)
         |> put_flash(
           :error,
           gettext("Not unpaired, as the device cannot be reached: %{reason}",
             reason: inspect(reason)
           )
         )}
    end
  end

  @impl true
  def handle_info({:attribute_changed, _endpoint, _cluster}, socket),
    do: {:noreply, assign(socket, bridge: bridge())}

  defp bridge do
    with fabrics when is_integer(fabrics) <- Bridge.fabrics(),
         {:ok, code} <- Bridge.setup_code() do
      %{fabrics: fabrics, code: String.replace(code, ~r/^(\d{4})(\d{3})(\d{4})$/, "\\1-\\2-\\3")}
    else
      _not_running -> nil
    end
  end

  defp pair_error(:invalid_setup_code), do: gettext("That is not a valid 11-digit setup code.")
  defp pair_error(:not_found), do: gettext("No device in pairing mode found for that code.")
  defp pair_error(:confirmation_failed), do: gettext("The device refused the code.")
  defp pair_error(:already_paired), do: gettext("Huismus already has a paired device.")
  defp pair_error(reason), do: gettext("Pairing failed: %{reason}", reason: inspect(reason))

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
            aria-label={gettext("Setup code")}
            required
          />
        </div>
        <.button variant="primary" disabled={@busy}>
          {if @busy, do: gettext("Pairing…"), else: gettext("Pair")}
        </.button>
      </.form>
      <div :if={@device} class="flex items-center gap-2">
        <span class="flex-1 text-sm">{gettext("Paired. Its devices are under Devices.")}</span>
        <.button
          :if={@unpair_failed}
          phx-click="forget"
          data-confirm={
            gettext(
              "Forget the device without telling it? Remove Huismus in the device's own app afterwards."
            )
          }
          disabled={@busy}
        >
          {gettext("Forget")}
        </.button>
        <.button
          id="unpair"
          phx-click="unpair"
          data-confirm={
            gettext(
              "Unpair? Huismus then has none of the devices behind it, and rules cannot use them until you pair again."
            )
          }
          disabled={@busy}
        >
          {gettext("Unpair")}
        </.button>
      </div>
      <p :if={@bridge && @bridge.fabrics == 0} id="bridge" class="text-sm">
        {gettext("Add Huismus to Apple Home or another Matter app with this setup code:")}
        <strong class="font-mono">{@bridge.code}</strong>. {gettext(
          "The app warns that Huismus is not certified; add it anyway."
        )}
      </p>
      <p :if={@bridge && @bridge.fabrics > 0} id="bridge" class="text-sm">
        {gettext("Huismus is in Apple Home or another Matter app.")}
      </p>
    </section>
    """
  end
end
