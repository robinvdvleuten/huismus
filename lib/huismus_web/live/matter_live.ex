defmodule HuismusWeb.MatterLive do
  @moduledoc """
  The Matter integration's section of the integrations page: paired nodes with
  live connection status, step-by-step pairing with actionable errors, in-memory
  diagnostics, and the setup code of Huismus's own bridge until a controller
  such as Apple Home pairs with it.
  """
  use HuismusWeb, :live_view

  alias Huismus.{Home, Matter}
  alias Huismus.Matter.{Bridge, SetupCode}
  alias HuismusWeb.Clock

  @steps [:discover, :pase, :commission, :verify]

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Bridge.subscribe()
      Matter.subscribe()
      Home.subscribe()
    end

    {:ok,
     socket
     |> assign(
       bridge: bridge(),
       busy: false,
       pairing: nil,
       unpair_failed: MapSet.new(),
       form: to_form(%{"setup_code" => ""})
     )
     |> load_matter()}
  end

  @impl true
  def handle_event("pair", %{"setup_code" => code}, socket) do
    case SetupCode.parse(code) do
      {:ok, _setup} ->
        parent = self()

        {:noreply,
         socket
         |> clear_flash()
         |> assign(
           busy: true,
           form: to_form(%{"setup_code" => code}),
           pairing: %{status: :running, step: :discover, note: nil, peer: nil, error: nil}
         )
         |> start_async(:pair, fn ->
           Matter.pair(code, "matter", on_progress: &send(parent, {:pair_progress, &1}))
         end)}

      {:error, :invalid_setup_code} ->
        {:noreply,
         socket
         |> clear_flash()
         |> assign(
           pairing: nil,
           form:
             to_form(%{"setup_code" => code},
               errors: [setup_code: {gettext("That is not a valid 11-digit setup code."), []}]
             )
         )}
    end
  end

  def handle_event("dismiss_pairing", _params, socket),
    do: {:noreply, assign(socket, pairing: nil)}

  def handle_event("unpair", %{"node" => node_id}, socket) do
    node_id = String.to_integer(node_id)
    {:noreply, unpair(socket, node_id, fn -> Matter.unpair(node_id) end)}
  end

  def handle_event("forget", %{"node" => node_id}, socket) do
    node_id = String.to_integer(node_id)
    {:noreply, unpair(socket, node_id, fn -> Matter.forget(node_id) end)}
  end

  defp unpair(socket, node_id, fun) do
    socket
    |> clear_flash()
    |> assign(busy: true)
    |> start_async({:unpair, node_id}, fun)
  end

  @impl true
  def handle_async(:pair, result, socket) do
    socket = socket |> assign(busy: false) |> load_matter()

    case result do
      {:ok, :ok} ->
        {:noreply,
         socket
         |> assign(pairing: nil, form: to_form(%{"setup_code" => ""}))
         |> put_flash(:info, gettext("Paired."))}

      {:ok, {:error, reason}} ->
        {:noreply, fail_pairing(socket, reason)}

      {:exit, reason} ->
        {:noreply, fail_pairing(socket, reason)}
    end
  end

  def handle_async({:unpair, node_id}, result, socket) do
    socket = socket |> assign(busy: false) |> load_matter()

    case result do
      {:ok, :ok} ->
        {:noreply,
         socket
         |> assign(unpair_failed: MapSet.delete(socket.assigns.unpair_failed, node_id))
         |> put_flash(:info, gettext("Unpaired."))}

      failed ->
        reason = with {:ok, {:error, reason}} <- failed, do: reason

        {:noreply,
         socket
         |> assign(unpair_failed: MapSet.put(socket.assigns.unpair_failed, node_id))
         |> put_flash(:error, unpair_error(reason))}
    end
  end

  @impl true
  def handle_info({:pair_progress, {:step, step}}, %{assigns: %{pairing: %{} = pairing}} = socket) do
    {:noreply, assign(socket, pairing: %{pairing | step: step, note: nil})}
  end

  def handle_info(
        {:pair_progress, {:trying_peer, peer, index, _total}},
        %{assigns: %{pairing: %{} = pairing}} = socket
      ) do
    note = if index > 1, do: gettext("Trying another matching device…"), else: pairing.note
    {:noreply, assign(socket, pairing: %{pairing | peer: peer, note: note})}
  end

  def handle_info(
        {:pair_progress, {:busy_retry, _phase, _wait_ms, _attempt, _max}},
        %{assigns: %{pairing: %{} = pairing}} = socket
      ) do
    {:noreply, assign(socket, pairing: %{pairing | note: gettext("Device is busy, retrying…")})}
  end

  def handle_info({:pair_progress, _event}, socket), do: {:noreply, socket}

  def handle_info({:attribute_changed, _endpoint, _cluster}, socket),
    do: {:noreply, assign(socket, bridge: bridge())}

  def handle_info(event, socket)
      when event in [:matter_nodes_changed, :matter_status_changed, :matter_events_changed] do
    {:noreply, load_matter(socket)}
  end

  def handle_info({event, _payload}, socket)
      when event in [:device_updated, :device_removed, :availability_changed] do
    {:noreply, assign(socket, devices_by_uid: devices_by_uid())}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  defp load_matter(socket) do
    assign(socket,
      nodes: Matter.nodes(),
      node_statuses: Matter.node_statuses(),
      events: Matter.events(),
      devices_by_uid: devices_by_uid()
    )
  end

  defp devices_by_uid do
    for device <- Home.devices(), device.entry == "matter", into: %{}, do: {device.uid, device}
  end

  defp fail_pairing(socket, reason) do
    pairing =
      socket.assigns.pairing ||
        %{status: :failed, step: :discover, note: nil, peer: nil, error: nil}

    assign(socket, pairing: %{pairing | status: :failed, note: nil, error: reason})
  end

  defp bridge do
    with fabrics when is_integer(fabrics) <- Bridge.fabrics(),
         {:ok, code} <- Bridge.setup_code() do
      %{fabrics: fabrics, code: String.replace(code, ~r/^(\d{4})(\d{3})(\d{4})$/, "\\1-\\2-\\3")}
    else
      _not_running -> nil
    end
  end

  defp node_device(node_id, node_statuses, devices_by_uid) do
    with %{node_uid: uid} when is_binary(uid) <- Map.get(node_statuses, node_id),
         device when not is_nil(device) <- Map.get(devices_by_uid, uid) do
      device
    else
      _ -> nil
    end
  end

  defp node_status(node_id, node_statuses) do
    Map.get(node_statuses, node_id, %{
      status: :connecting,
      connected_at: nil,
      last_report_at: nil,
      last_error: nil,
      peer: nil
    })
  end

  defp status_badge_class(:connected), do: "badge-success"
  defp status_badge_class(:unreachable), do: "badge-error"
  defp status_badge_class(_connecting), do: "badge-ghost"

  defp status_label(:connected), do: gettext("Connected")
  defp status_label(:unreachable), do: gettext("Cannot be reached")
  defp status_label(_connecting), do: gettext("Connecting…")

  defp status_subtitle(%{status: :connected, last_report_at: %DateTime{} = at}) do
    gettext("Last report at %{time}", time: Clock.local_seconds(at))
  end

  defp status_subtitle(%{status: :connected, connected_at: %DateTime{} = at}) do
    gettext("Connected at %{time}", time: Clock.local_seconds(at))
  end

  defp status_subtitle(%{status: :connected}), do: gettext("Subscribed")

  defp status_subtitle(%{status: :unreachable, last_error: reason, last_report_at: last_at}) do
    parts =
      [
        unreachable_reason(reason),
        last_at && gettext("last heard at %{time}", time: Clock.local_seconds(last_at)),
        gettext("retrying")
      ]
      |> Enum.reject(&is_nil/1)

    Enum.join(parts, " · ")
  end

  defp status_subtitle(_connecting), do: gettext("Opening connection…")

  defp unreachable_reason(:not_found), do: gettext("Not found on the network")
  defp unreachable_reason(:timeout), do: gettext("Did not answer")
  defp unreachable_reason(:quiet), do: gettext("Stopped reporting")
  defp unreachable_reason(:session_closed), do: gettext("Device closed connection")
  defp unreachable_reason({:status_report, :busy}), do: gettext("Device is busy")

  defp unreachable_reason({:status_report, :no_shared_trust_roots}),
    do: gettext("Fabric not recognized")

  defp unreachable_reason(_other), do: gettext("Connection failed")

  defp steps, do: @steps

  defp step_label(:discover), do: gettext("Finding device")
  defp step_label(:pase), do: gettext("Connecting")
  defp step_label(:commission), do: gettext("Adding to Huismus")
  defp step_label(:verify), do: gettext("Verifying connection")

  defp step_state(step, %{status: status, step: current}) do
    step_idx = Enum.find_index(@steps, &(&1 == step))
    current_idx = Enum.find_index(@steps, &(&1 == current)) || 0

    cond do
      step_idx < current_idx -> :done
      step_idx == current_idx and status == :failed -> :failed
      step_idx == current_idx -> :active
      true -> :pending
    end
  end

  defp pair_error_copy(:not_found, _step) do
    {gettext("No device in pairing mode found for that code."),
     gettext(
       "Check that pairing mode is open in the device's app and the device is on the same network."
     )}
  end

  defp pair_error_copy(:confirmation_failed, _step) do
    {gettext("The device refused the setup code."),
     gettext("Check the digits, or request a new code in the device's app.")}
  end

  defp pair_error_copy({:status_report, :busy}, _step) do
    {gettext("The device is busy."),
     gettext(
       "Wait a few seconds and try again. If another app is pairing with it, finish or close that first."
     )}
  end

  defp pair_error_copy({:status_report, :invalid_parameter}, _step) do
    {gettext("The device rejected the pairing request."),
     gettext("Its pairing window may have closed. Open pairing mode again for a fresh code.")}
  end

  defp pair_error_copy({:status_report, :no_shared_trust_roots}, _step) do
    {gettext("The device did not recognize Huismus after setup."),
     gettext(
       "Try pairing again. If Huismus is already listed in the device's app, remove it there first."
     )}
  end

  defp pair_error_copy({:status_report, code}, _step)
       when code in [:close_session, :session_not_found] do
    {gettext("The device closed the connection."),
     gettext("Open pairing mode again and try once more.")}
  end

  defp pair_error_copy(:timeout, step) when step in [:commission, :verify] do
    {gettext("The device stopped answering during setup."),
     gettext(
       "Try pairing again. If Huismus appears in the device's app under Matter controllers, remove it there first."
     )}
  end

  defp pair_error_copy(:timeout, _step) do
    {gettext("The device did not answer."),
     gettext(
       "It was found on the network, but did not reply. Check that it is powered on and still in pairing mode."
     )}
  end

  defp pair_error_copy({:refused, %{0 => 9}}, _step) do
    {gettext("The device has no room for another controller."),
     gettext("Remove an unused app or controller in the device's own app, then try again.")}
  end

  defp pair_error_copy({:refused, %{0 => 5}}, _step) do
    {gettext("The device is already paired with Huismus."),
     gettext("Remove Huismus in the device's own app, then pair again.")}
  end

  defp pair_error_copy({:refused, _response}, _step) do
    {gettext("The device refused to complete setup."),
     gettext("Open pairing mode again and try once more.")}
  end

  defp pair_error_copy(reason, _step)
       when reason in [:invalid_csr, :untrusted_certificate, :decryption_failed] do
    {gettext("Huismus could not verify the device's reply."), gettext("Try pairing again.")}
  end

  defp pair_error_copy({:unexpected_message, _opcode}, _step) do
    {gettext("The device sent an unexpected reply."), gettext("Try pairing again.")}
  end

  defp pair_error_copy(reason, _step)
       when reason in [:unexpected_message, :unexpected_response] do
    {gettext("The device sent an unexpected reply."), gettext("Try pairing again.")}
  end

  defp pair_error_copy(_reason, _step) do
    {gettext("Pairing did not complete."), gettext("Try again. Technical details are below.")}
  end

  defp unpair_error(:not_found),
    do: gettext("Not unpaired: the device could not be found on the network.")

  defp unpair_error(:timeout),
    do: gettext("Not unpaired: the device did not answer.")

  defp unpair_error({:status_report, :busy}),
    do: gettext("Not unpaired: the device is busy. Try again in a moment.")

  defp unpair_error({:status_report, :no_shared_trust_roots}),
    do: gettext("Not unpaired: the device no longer recognizes Huismus. You can forget it below.")

  defp unpair_error(_reason),
    do: gettext("Not unpaired: the device could not be reached.")

  defp technical_phase(:discover), do: "Discovery"
  defp technical_phase(:pase), do: "PASE"
  defp technical_phase(:commission), do: "Commissioning"
  defp technical_phase(:verify), do: "CASE"

  defp technical_error({:status_report, :no_shared_trust_roots}),
    do: "StatusReport: no_shared_trust_roots (0x0001)"

  defp technical_error({:status_report, :invalid_parameter}),
    do: "StatusReport: invalid_parameter (0x0002)"

  defp technical_error({:status_report, :close_session}),
    do: "StatusReport: close_session (0x0003)"

  defp technical_error({:status_report, :busy}),
    do: "StatusReport: busy (0x0004)"

  defp technical_error({:status_report, :session_not_found}),
    do: "StatusReport: session_not_found (0x0005)"

  defp technical_error({:status_report, other}),
    do: "StatusReport: #{inspect(other)}"

  defp technical_error({:unexpected_message, opcode}),
    do: "unexpected_message (#{inspect(opcode)})"

  defp technical_error(reason), do: inspect(reason)

  defp pairing_copy_text(pairing) do
    [
      "Phase: #{technical_phase(pairing.step)}",
      pairing.peer && "Peer: #{pairing.peer}",
      "Error: #{technical_error(pairing.error)}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp diagnostics_copy_text(events) do
    Enum.map_join(events, "\n", fn event ->
      peer = if event.peer, do: " (#{event.peer})", else: ""

      "#{Clock.local_seconds(event.at)} [#{event.level}] #{scope_label(event.scope)}: #{event.message}#{peer}"
    end)
  end

  defp scope_label(:pairing), do: "Pairing"
  defp scope_label({:node, node_id}), do: "##{Integer.to_string(node_id, 16)}"

  defp level_dot_class(:error), do: "bg-error"
  defp level_dot_class(:warning), do: "bg-warning"
  defp level_dot_class(_info), do: "bg-base-content/30"

  @impl true
  def render(assigns) do
    ~H"""
    <section class="space-y-4">
      <.flash kind={:info} flash={@flash} id="matter-flash-info" />
      <.flash kind={:error} flash={@flash} id="matter-flash-error" />

      <div :if={@nodes != []} class="space-y-2">
        <ul
          id="matter-nodes"
          class="divide-y divide-base-300 rounded-box border border-base-300"
        >
          <li
            :for={node <- @nodes}
            id={"matter-node-#{node.node_id}"}
            class="flex flex-wrap items-center justify-between gap-3 p-3 text-sm"
          >
            <% status = node_status(node.node_id, @node_statuses) %>
            <% device = node_device(node.node_id, @node_statuses, @devices_by_uid) %>
            <div class="min-w-0 flex-1 space-y-0.5">
              <div class="flex flex-wrap items-center gap-2">
                <%= if device do %>
                  <.link navigate={~p"/devices/#{device.id}"} class="font-medium hover:underline">
                    {device.name}
                  </.link>
                <% else %>
                  <span class="font-medium">{gettext("Matter device")}</span>
                <% end %>
                <span class="font-mono text-xs text-base-content/60">
                  (#{Integer.to_string(node.node_id, 16)})
                </span>
                <span
                  id={"matter-node-status-#{node.node_id}"}
                  class={["badge badge-sm", status_badge_class(status.status)]}
                >
                  {status_label(status.status)}
                </span>
              </div>
              <p class="text-xs text-base-content/70 tabular-nums">
                {status_subtitle(status)}
              </p>
            </div>
            <div class="flex items-center gap-2">
              <.button
                :if={MapSet.member?(@unpair_failed, node.node_id)}
                id={"forget-#{node.node_id}"}
                class="btn btn-sm btn-primary btn-soft"
                phx-click="forget"
                phx-value-node={node.node_id}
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
                id={"unpair-#{node.node_id}"}
                class="btn btn-sm btn-primary btn-soft"
                phx-click="unpair"
                phx-value-node={node.node_id}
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
          </li>
        </ul>
        <p class="text-xs text-base-content/70">
          {gettext("Paired devices appear under")}
          <.link navigate={~p"/"} class="link">{gettext("Devices")}</.link>.
        </p>
      </div>

      <.form for={@form} id="pair-form" phx-submit="pair" class="flex items-start gap-2">
        <div class="flex-1">
          <.input
            field={@form[:setup_code]}
            inputmode="numeric"
            autocomplete="off"
            placeholder="1234-567-8901"
            aria-label={gettext("Setup code")}
            readonly={@busy}
            required
          />
        </div>
        <.button variant="primary" disabled={@busy}>
          {if @busy, do: gettext("Pairing…"), else: gettext("Pair")}
        </.button>
      </.form>

      <div
        :if={@pairing}
        id="matter-pairing-status"
        role={if(@pairing.status == :failed, do: "alert")}
        aria-live={if(@pairing.status == :running, do: "polite")}
        class={[
          "rounded-box border p-3 text-sm space-y-3",
          if(@pairing.status == :failed,
            do: "border-error/40 bg-error/5",
            else: "border-base-300 bg-base-200/40"
          )
        ]}
      >
        <%= if @pairing.status == :failed do %>
          <% {headline, guidance} = pair_error_copy(@pairing.error, @pairing.step) %>
          <div class="flex items-start justify-between gap-2">
            <div class="space-y-0.5">
              <p id="matter-pairing-error-headline" class="font-medium text-base-content">
                {headline}
              </p>
              <p class="text-base-content/80">{guidance}</p>
            </div>
            <button
              type="button"
              id="dismiss-pairing-status"
              phx-click="dismiss_pairing"
              class="btn btn-xs btn-ghost btn-square text-base-content/60"
              aria-label={gettext("Dismiss")}
            >
              <.icon name="hero-x-mark-mini" class="size-4" />
            </button>
          </div>
        <% end %>

        <ol id="matter-pairing-steps" class="space-y-1.5">
          <li
            :for={step <- steps()}
            id={"matter-step-#{step}"}
            class="flex items-start gap-2"
          >
            <% state = step_state(step, @pairing) %>
            <span class="mt-0.5 flex size-4 shrink-0 items-center justify-center">
              <%= cond do %>
                <% state == :done -> %>
                  <.icon name="hero-check-circle-mini" class="size-4 text-success" />
                <% state == :active -> %>
                  <.icon
                    name="hero-arrow-path-mini"
                    class="size-4 text-primary motion-safe:animate-spin"
                  />
                <% state == :failed -> %>
                  <.icon name="hero-x-circle-mini" class="size-4 text-error" />
                <% true -> %>
                  <span class="size-3 rounded-full border border-base-content/25" />
              <% end %>
            </span>
            <div class="min-w-0 flex-1">
              <p class={[
                state == :done && "text-base-content/80",
                state == :active && "font-medium text-base-content",
                state == :failed && "font-medium text-error",
                state == :pending && "text-base-content/45"
              ]}>
                {step_label(step)}
              </p>
              <p :if={state == :active && @pairing.note} class="text-xs text-base-content/70">
                {@pairing.note}
              </p>
            </div>
          </li>
        </ol>

        <details
          :if={@pairing.status == :failed}
          id="matter-pairing-details"
          phx-mounted={JS.ignore_attributes("open")}
          class="border-t border-base-300/80 pt-2 text-xs"
        >
          <summary class="cursor-pointer text-base-content/70 hover:text-base-content">
            {gettext("Technical details")}
          </summary>
          <div class="mt-2 flex items-start justify-between gap-2">
            <dl class="grid grid-cols-[auto_1fr] gap-x-3 gap-y-1 font-mono text-base-content/80">
              <dt class="text-base-content/60">Phase</dt>
              <dd>{technical_phase(@pairing.step)}</dd>
              <%= if @pairing.peer do %>
                <dt class="text-base-content/60">Peer</dt>
                <dd>{@pairing.peer}</dd>
              <% end %>
              <dt class="text-base-content/60">Error</dt>
              <dd class="break-all">{technical_error(@pairing.error)}</dd>
            </dl>
            <button
              type="button"
              id="copy-pairing-details"
              phx-hook=".CopyText"
              data-copy-text={pairing_copy_text(@pairing)}
              data-copied-label={gettext("Copied")}
              class="btn btn-xs btn-ghost shrink-0"
            >
              {gettext("Copy")}
            </button>
          </div>
        </details>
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

      <details
        :if={@events != [] or @nodes != []}
        id="matter-diagnostics"
        phx-mounted={JS.ignore_attributes("open")}
        class="text-sm"
      >
        <summary class="cursor-pointer text-base-content/70 hover:text-base-content">
          {gettext("Diagnostics")}
        </summary>
        <div class="mt-2 space-y-2">
          <div class="flex items-center justify-between gap-2 text-xs text-base-content/60">
            <span>{gettext("Recent Matter events (kept in memory only)")}</span>
            <button
              :if={@events != []}
              type="button"
              id="copy-matter-diagnostics"
              phx-hook=".CopyText"
              data-copy-text={diagnostics_copy_text(@events)}
              data-copied-label={gettext("Copied")}
              class="btn btn-xs btn-ghost"
            >
              {gettext("Copy")}
            </button>
          </div>
          <p :if={@events == []} class="text-xs text-base-content/60">
            {gettext("No recent events.")}
          </p>
          <ul
            :if={@events != []}
            id="matter-events"
            class="max-h-72 overflow-y-auto divide-y divide-base-300 rounded-box border border-base-300 bg-base-200/40 text-xs"
          >
            <li
              :for={event <- @events}
              id={"matter-event-#{event.id}"}
              class="flex flex-wrap items-baseline gap-x-2 gap-y-0.5 px-3 py-2"
            >
              <span class="font-mono tabular-nums text-base-content/60">
                {Clock.local_seconds(event.at)}
              </span>
              <span class={["size-1.5 rounded-full self-center", level_dot_class(event.level)]} />
              <span class="font-mono text-base-content/60">{scope_label(event.scope)}</span>
              <span class="min-w-0 flex-1 break-words text-base-content/90">{event.message}</span>
              <span :if={event.peer} class="font-mono text-base-content/50">{event.peer}</span>
            </li>
          </ul>
        </div>
      </details>

      <script :type={Phoenix.LiveView.ColocatedHook} name=".CopyText">
        export default {
          mounted() {
            this.el.addEventListener("click", async () => {
              const text = this.el.dataset.copyText || ""
              if (!text || !navigator.clipboard) return
              try {
                await navigator.clipboard.writeText(text)
                const original = this.el.dataset.originalLabel || this.el.textContent
                this.el.dataset.originalLabel = original
                this.el.textContent = this.el.dataset.copiedLabel || "Copied"
                clearTimeout(this.timer)
                this.timer = setTimeout(() => {
                  this.el.textContent = original
                }, 2000)
              } catch (_err) {}
            })
          },
          destroyed() {
            clearTimeout(this.timer)
          }
        }
      </script>
    </section>
    """
  end
end
