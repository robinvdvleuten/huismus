defmodule HuismusWeb.DeviceLive do
  @moduledoc """
  Everything about one device: what it reports, its controls, the rule that
  sets it, and the form to give it a name and an area.
  """
  use HuismusWeb, :live_view

  import HuismusWeb.DeviceComponents
  import HuismusWeb.HistoryComponents
  import HuismusWeb.RuleComponents, only: [index: 1]

  alias Huismus.{History, Home, Rules}
  alias Huismus.Rules.{Rule, Runner}
  alias HuismusWeb.{Capability, Clock}

  @new "new"

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket) do
      Home.subscribe(id)
      Rules.subscribe()
    end

    socket = socket |> assign(history_range: :day) |> load(id)

    with %{device: device} <- socket.assigns do
      {:ok, assign(socket, areas: Home.areas(), form: device_form(device_params(device)))}
    else
      _gone -> {:ok, socket}
    end
  end

  defp device_params(device) do
    capabilities =
      Map.new(device.capabilities, fn cap ->
        {cap.key, %{"name" => cap.own_name || "", "hidden" => cap.hidden}}
      end)

    %{
      "name" => device.own_name,
      "area_id" => device.area && device.area.id,
      "hidden" => device.hidden,
      "capabilities" => capabilities
    }
  end

  @impl true
  def handle_info(:rules_changed, socket),
    do: {:noreply, load(socket, socket.assigns.device.id, Rules.list())}

  def handle_info(_event, socket),
    do: {:noreply, load(socket, socket.assigns.device.id, Runner.list())}

  defp load(socket, id, saved \\ Runner.list()) do
    case Home.device(id) do
      nil ->
        socket
        |> put_flash(:error, gettext("That device is gone."))
        |> push_navigate(to: ~p"/")

      device ->
        range = Map.get(socket.assigns, :history_range, :day)

        assign(socket,
          page_title: Capability.device_name(device),
          device: device,
          rules: index(saved),
          wanted: Runner.memory().devices,
          history: History.for_device(device, range)
        )
    end
  end

  defp device_form(params, errors \\ []), do: to_form(params, as: :device, errors: errors)

  @impl true
  def handle_event("history_range", %{"range" => range}, socket) when range in ["day", "week"] do
    range_atom = if range == "week", do: :week, else: :day

    {:noreply,
     assign(socket,
       history_range: range_atom,
       history: History.for_device(socket.assigns.device, range_atom)
     )}
  end

  def handle_event("change", %{"device" => params}, socket),
    do: {:noreply, assign(socket, form: device_form(params))}

  def handle_event("save", %{"device" => params}, socket) do
    existing_cfg = Map.get(socket.assigns.device, :capabilities_config) || %{}
    merged_cfg = Map.merge(existing_cfg, params["capabilities"] || %{})

    with {:ok, area_id} <- area_id(params),
         attrs = %{
           "name" => params["name"],
           "area_id" => area_id,
           "hidden" => params["hidden"] in [true, "true", "on", "1"],
           "capabilities_config" => merged_cfg
         },
         :ok <- Home.describe(socket.assigns.device.id, attrs) do
      {:noreply, push_navigate(socket, to: ~p"/#device-#{socket.assigns.device.id}")}
    else
      {:error, :unknown_device} ->
        {:noreply, put_flash(socket, :error, gettext("That device is gone."))}

      {:error, %{data: %Home.Area{}, errors: [name: error]}} ->
        {:noreply, assign(socket, form: device_form(params, new_area: error))}

      {:error, %{errors: errors}} ->
        {:noreply, assign(socket, areas: Home.areas(), form: device_form(params, errors))}
    end
  end

  defp area_id(%{"area_id" => @new} = params),
    do: with({:ok, area} <- Home.add_area(params["new_area"]), do: {:ok, area.id})

  defp area_id(params), do: {:ok, params["area_id"]}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:devices} active_alarms={@active_alarms}>
      <.header>
        {@page_title}
        <:subtitle>
          <span :if={@device.own_name}>{@device.announced_name} · </span>
          <span id="device-uid" class="font-mono text-xs select-all">{@device.uid}</span>
        </:subtitle>
      </.header>
      <section
        id="device-now"
        class="space-y-3 rounded-box border border-base-300 p-4 text-sm"
      >
        <div :if={!Home.reachable?(@device)} class="space-y-1"><.lost device={@device} /></div>
        <.controls device={@device} wanted={@wanted} rules={@rules} show_hidden={true} />
        <dl :if={@device.capabilities != []} class="divide-y divide-base-300">
          <div
            :for={capability <- Enum.reject(@device.capabilities, &control?/1)}
            id={"value-#{capability.key}"}
            class="flex flex-wrap items-baseline justify-between gap-x-4 py-2"
          >
            <dt class="flex items-center gap-2">
              <span>{Capability.label(capability)}</span>
              <span
                :if={capability.hidden}
                id={"hidden-badge-#{capability.key}"}
                class="badge badge-ghost badge-xs"
              >
                {gettext("Hidden")}
              </span>
            </dt>
            <dd class="text-right tabular-nums">
              <%= if Home.reachable?(@device) do %>
                {Capability.words(capability.kind, capability.state.value)}
                <span :if={capability.state.last_reported} class="text-base-content/70">
                  · {Clock.local(capability.state.last_reported)}
                </span>
              <% else %>
                {gettext("unknown")}
                <span :if={capability.state.value != nil} class="text-base-content/70">
                  · {gettext("%{value} at %{time}",
                    value: Capability.words(capability.kind, capability.state.value),
                    time: Clock.local(capability.state.last_reported)
                  )}
                </span>
              <% end %>
            </dd>
          </div>
        </dl>
        <% device_uses = uses(@rules, @device.id) %>
        <p :if={device_uses != []} id="device-rules" class="flex flex-wrap gap-x-3">
          {gettext("Used by")}
          <.link
            :for={{id, number} <- device_uses}
            navigate={~p"/rules#rule-#{id}"}
            class="link"
          >
            {gettext("rule %{number}", number: number)}
          </.link>
        </p>
        <p :if={@device.capabilities == [] and Home.reachable?(@device)}>{gettext("Connected")}</p>
      </section>
      <.history_section device={@device} history={@history} range={@history_range} />
      <.form for={@form} id="device-form" phx-change="change" phx-submit="save" class="space-y-2">
        <.input
          field={@form[:name]}
          label={gettext("Name")}
          placeholder={@device.announced_name}
          maxlength="100"
          autocomplete="off"
        />
        <.input
          field={@form[:area_id]}
          type="select"
          label={gettext("Area")}
          prompt={gettext("No area")}
          options={Enum.map(@areas, &{&1.name, &1.id}) ++ [{gettext("New area…"), new()}]}
        />
        <.input
          :if={@form[:area_id].value == new()}
          field={@form[:new_area]}
          label={gettext("Name of the new area")}
          maxlength="100"
          autocomplete="off"
          phx-mounted={JS.focus()}
          required
        />
        <.input
          field={@form[:hidden]}
          id="device-hidden"
          type="checkbox"
          label={gettext("Hide from Devices page")}
        />
        <fieldset
          :if={@device.capabilities != []}
          id="device-capabilities-config"
          class="space-y-2 rounded-box border border-base-300 p-3"
        >
          <legend class="px-1 text-sm font-semibold">{gettext("Capabilities")}</legend>
          <div
            :for={cap <- @device.capabilities}
            class="flex flex-wrap items-center gap-3 text-sm"
          >
            <% cap_params = get_in(@form.params, ["capabilities", cap.key]) || %{} %>
            <div class="min-w-44 flex-1">
              <% default_label = cap[:announced_name] || Capability.name(cap.kind) %>
              <.input
                id={"cap-name-#{cap.key}"}
                name={"device[capabilities][#{cap.key}][name]"}
                type="text"
                label={default_label}
                value={Map.get(cap_params, "name", cap.own_name || "")}
                placeholder={default_label}
                maxlength="100"
                autocomplete="off"
              />
            </div>
            <label class="flex cursor-pointer items-center gap-2 pt-5 text-xs">
              <input
                type="hidden"
                name={"device[capabilities][#{cap.key}][hidden]"}
                value="false"
              />
              <input
                id={"cap-hidden-#{cap.key}"}
                type="checkbox"
                name={"device[capabilities][#{cap.key}][hidden]"}
                value="true"
                checked={Map.get(cap_params, "hidden", cap.hidden) in [true, "true", "on", "1"]}
                class="checkbox checkbox-sm"
              />
              <span>{gettext("Hide")}</span>
            </label>
          </div>
        </fieldset>
        <div class="flex gap-2 pt-2">
          <.button variant="primary" phx-disable-with={gettext("Saving")}>{gettext("Save")}</.button>
          <.button navigate={~p"/#device-#{@device.id}"} class="btn btn-ghost">{gettext("Cancel")}</.button>
        </div>
      </.form>
    </Layouts.app>
    """
  end

  defp new, do: @new

  defp uses(rules, device_id) do
    for {id, %{rule: rule, number: number}} <- Enum.sort_by(rules, &elem(&1, 1).number),
        device_id in Rule.devices(rule) or
          device_id == Rule.trigger_device(rule) or
          Enum.any?(Rule.all_reads(rule), &(elem(&1, 0) == device_id)),
        do: {id, number}
  end
end
