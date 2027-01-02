defmodule HuismusWeb.IntegrationsLive do
  @moduledoc """
  Shows and configures Huismus's integrations: Matter pairing and bridge, the
  shared MQTT broker (stored in SQLite with environment variables as defaults),
  MQTT Discovery, and the Itho Daalderop add-on.
  """
  use HuismusWeb, :live_view

  alias Huismus.Integration.{Entries, Manager}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Entries.subscribe()

    {:ok,
     socket
     |> assign(page_title: gettext("Integrations"))
     |> load_state()}
  end

  @impl true
  def handle_event("save_broker", %{"broker" => params}, socket) do
    case Entries.save_broker(params) do
      {:ok, _config} ->
        {:noreply,
         socket
         |> load_state()
         |> put_flash(:info, gettext("MQTT broker settings saved."))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, broker_form: broker_form_from_changeset(changeset))}

      {:error, {:broker_start_failed, reason}} ->
        form =
          to_form(Map.put(params, "password", ""),
            as: :broker,
            errors: [port: {broker_error_message(reason), []}]
          )

        {:noreply, assign(socket, broker_form: form)}
    end
  end

  def handle_event("save_mqtt", %{"mqtt" => params}, socket) do
    case Entries.save_mqtt(params) do
      {:ok, _config} ->
        {:noreply,
         socket
         |> load_state()
         |> put_flash(:info, gettext("MQTT Discovery settings saved."))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, mqtt_form: to_form(changeset, as: :mqtt))}
    end
  end

  def handle_event("toggle_entry", %{"id" => "mqtt"}, socket) do
    next = not socket.assigns.mqtt_entry.enabled

    case Entries.save_mqtt(%{"enabled" => next}) do
      {:ok, _config} ->
        {:noreply, load_state(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Could not update MQTT."))}
    end
  end

  def handle_event("toggle_entry", %{"id" => "itho"}, socket) do
    next = not socket.assigns.itho_entry.enabled

    case Entries.save_itho(%{"enabled" => next}) do
      {:ok, _config} ->
        {:noreply, load_state(socket)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Could not update Itho."))}
    end
  end

  def handle_event("reset_entry", %{"id" => id}, socket)
      when id in ["mqtt_broker", "mqtt", "itho"] do
    case Entries.reset(id) do
      {:ok, _config} ->
        {:noreply,
         socket
         |> load_state()
         |> put_flash(:info, gettext("Reset to defaults."))}

      {:error, {:broker_start_failed, reason}} ->
        {:noreply, put_flash(socket, :error, broker_error_message(reason))}
    end
  end

  @impl true
  def handle_info(:integrations_changed, socket), do: {:noreply, load_state(socket)}
  def handle_info(_event, socket), do: {:noreply, socket}

  defp load_state(socket) do
    broker = Entries.broker()
    mqtt_entry = Entries.entry("mqtt")
    itho_entry = Entries.entry("itho")
    broker_status = Manager.broker_status()

    assign(socket,
      broker: broker,
      broker_status: broker_status,
      mqtt_entry: mqtt_entry,
      itho_entry: itho_entry,
      mqtt_running: Manager.running?("mqtt"),
      itho_running: Manager.running?("itho"),
      broker_form: broker_form(broker),
      mqtt_form:
        to_form(
          %{
            "enabled" => mqtt_entry.enabled,
            "discovery_prefix" => mqtt_entry.discovery_prefix
          },
          as: :mqtt
        )
    )
  end

  defp broker_form(broker) do
    to_form(
      %{
        "enabled" => broker.enabled,
        "port" => broker.port,
        "username" => broker.username || "",
        "password" => ""
      },
      as: :broker
    )
  end

  defp broker_form_from_changeset(changeset) do
    changeset
    |> Ecto.Changeset.delete_change(:password)
    |> Map.update!(:params, fn
      %{} = params -> Map.put(params, "password", "")
      other -> other
    end)
    |> to_form(as: :broker)
  end

  defp broker_status_label(%{running: true, port: port}, _broker),
    do: gettext("Running on port %{port}", port: port)

  defp broker_status_label(%{error: error}, _broker) when error != nil,
    do: gettext("Failed to start")

  defp broker_status_label(_status, %{enabled: false, configured?: false, source: :default}),
    do: gettext("Not configured")

  defp broker_status_label(_status, %{enabled: false}), do: gettext("Disabled")
  defp broker_status_label(_status, %{configured?: false}), do: gettext("Not configured")
  defp broker_status_label(_status, _broker), do: gettext("Stopped")

  defp broker_status_class(%{running: true}), do: "badge-success"
  defp broker_status_class(%{error: error}) when error != nil, do: "badge-error"
  defp broker_status_class(_status), do: "badge-ghost"

  defp source_label(:db), do: gettext("Saved in Huismus")
  defp source_label(:env), do: gettext("Environment variables")
  defp source_label(:default), do: nil

  defp broker_error_message(:eaddrinuse),
    do: gettext("That port is already in use.")

  defp broker_error_message(:eacces),
    do: gettext("Permission denied to bind that port.")

  defp broker_error_message(reason),
    do: gettext("Could not start broker: %{reason}", reason: inspect(reason))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:integrations} active_alarms={@active_alarms}>
      <.header>{@page_title}</.header>

      <div class="space-y-6 pb-8">
        <section id="matter-section" class="space-y-3 rounded-box border border-base-300 p-4">
          <h2 class="font-semibold">Matter</h2>
          {live_render(@socket, HuismusWeb.MatterLive, id: "matter")}
        </section>

        <section id="mqtt-broker-section" class="space-y-4 rounded-box border border-base-300 p-4">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <div class="flex flex-wrap items-center gap-2">
              <h2 class="font-semibold">{gettext("MQTT Broker")}</h2>
              <span
                id="mqtt-broker-status"
                class={["badge badge-sm", broker_status_class(@broker_status)]}
              >
                {broker_status_label(@broker_status, @broker)}
              </span>
            </div>
            <span
              :if={source_label(@broker.source)}
              id="mqtt-broker-source"
              class="text-xs text-base-content/60"
            >
              {source_label(@broker.source)}
            </span>
          </div>

          <.form
            for={@broker_form}
            id="mqtt-broker-form"
            phx-submit="save_broker"
            class="space-y-3"
          >
            <.input
              field={@broker_form[:enabled]}
              type="checkbox"
              label={gettext("Enable MQTT broker")}
            />
            <div class="grid gap-3 sm:grid-cols-3">
              <.input
                field={@broker_form[:port]}
                type="number"
                label={gettext("Port")}
                min="1"
                max="65535"
              />
              <.input
                field={@broker_form[:username]}
                type="text"
                label={gettext("Username")}
                autocomplete="off"
              />
              <.input
                field={@broker_form[:password]}
                type="password"
                label={gettext("Password")}
                placeholder={
                  if(@broker.has_password?,
                    do: gettext("Leave blank to keep current"),
                    else: ""
                  )
                }
                autocomplete="new-password"
              />
            </div>
            <div class="flex flex-wrap items-center gap-2">
              <.button id="save-mqtt-broker" variant="primary" phx-disable-with={gettext("Saving…")}>
                {gettext("Save")}
              </.button>
              <button
                :if={@broker.source == :db}
                id="reset-mqtt-broker"
                type="button"
                class="btn btn-ghost"
                phx-click="reset_entry"
                phx-value-id="mqtt_broker"
              >
                {gettext("Reset to defaults")}
              </button>
            </div>
          </.form>
        </section>

        <section id="mqtt-section" class="space-y-3 rounded-box border border-base-300 p-4">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <h2 class="font-semibold">MQTT</h2>
            <button
              id="mqtt-toggle"
              type="button"
              class="btn btn-sm btn-ghost"
              phx-click="toggle_entry"
              phx-value-id="mqtt"
              disabled={not @broker_status.running}
            >
              {if(@mqtt_entry.enabled, do: gettext("Disable"), else: gettext("Enable"))}
            </button>
          </div>

          <%= if @mqtt_running do %>
            {live_render(@socket, HuismusWeb.MqttLive, id: "mqtt")}
            <.form
              for={@mqtt_form}
              id="mqtt-config-form"
              phx-submit="save_mqtt"
              class="flex flex-wrap items-end gap-2 pt-2"
            >
              <div class="min-w-48 flex-1">
                <.input
                  field={@mqtt_form[:discovery_prefix]}
                  type="text"
                  label={gettext("Discovery prefix")}
                  autocomplete="off"
                />
              </div>
              <.button
                id="save-mqtt-config"
                class="btn btn-sm btn-soft"
                phx-disable-with={gettext("Saving…")}
              >
                {gettext("Save")}
              </.button>
            </.form>
          <% else %>
            <p id="mqtt-disabled-note" class="text-sm text-base-content/70">
              <%= if @broker_status.running do %>
                {gettext("Disabled.")}
              <% else %>
                {gettext("Enable and configure the MQTT broker above to use MQTT Discovery.")}
              <% end %>
            </p>
          <% end %>
        </section>

        <section id="itho-section" class="space-y-3 rounded-box border border-base-300 p-4">
          <div class="flex flex-wrap items-center justify-between gap-2">
            <h2 class="font-semibold">Itho Daalderop (NRG.Watch add-on)</h2>
            <button
              id="itho-toggle"
              type="button"
              class="btn btn-sm btn-ghost"
              phx-click="toggle_entry"
              phx-value-id="itho"
              disabled={not @broker_status.running}
            >
              {if(@itho_entry.enabled, do: gettext("Disable"), else: gettext("Enable"))}
            </button>
          </div>

          <%= if @itho_running do %>
            {live_render(@socket, HuismusWeb.IthoLive, id: "itho")}
          <% else %>
            <p id="itho-disabled-note" class="text-sm text-base-content/70">
              <%= if @broker_status.running do %>
                {gettext("Disabled.")}
              <% else %>
                {gettext("Enable and configure the MQTT broker above to use Itho.")}
              <% end %>
            </p>
          <% end %>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
