defmodule HuismusWeb.DeviceLive do
  @moduledoc """
  Everything about one device: what it reports, its controls, the rule that
  sets it, and the form to give it a name and an area.
  """
  use HuismusWeb, :live_view

  import HuismusWeb.DeviceComponents
  import HuismusWeb.RuleComponents, only: [index: 1]

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.Rule
  alias HuismusWeb.{Capability, Clock}

  # The option of the select that shows the field for a new area.
  @new "new"

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    if connected?(socket) do
      Home.subscribe(id)
      Rules.subscribe()
    end

    socket = load(socket, id)

    with %{device: device} <- socket.assigns do
      params = %{"name" => device.own_name, "area_id" => device.area && device.area.id}
      {:ok, assign(socket, areas: Home.areas(), form: device_form(params))}
    else
      _gone -> {:ok, socket}
    end
  end

  @impl true
  def handle_info(:rules_changed, socket),
    do: {:noreply, load(socket, socket.assigns.device.id, Rules.list())}

  def handle_info(_event, socket),
    do: {:noreply, load(socket, socket.assigns.device.id, Rules.live_list())}

  defp load(socket, id, saved \\ Rules.live_list()) do
    case Home.device(id) do
      nil ->
        socket
        |> put_flash(:error, gettext("That device is gone."))
        |> push_navigate(to: ~p"/")

      device ->
        assign(socket,
          page_title: Capability.device_name(device),
          device: device,
          rules: index(saved),
          wanted: Rules.live_memory().devices
        )
    end
  end

  defp device_form(params, errors \\ []), do: to_form(params, as: :device, errors: errors)

  @impl true
  def handle_event("change", %{"device" => params}, socket),
    do: {:noreply, assign(socket, form: device_form(params))}

  def handle_event("save", %{"device" => params}, socket) do
    with {:ok, area_id} <- area_id(params),
         attrs = %{"name" => params["name"], "area_id" => area_id},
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
    <Layouts.app flash={@flash} page={:devices}>
      <.header>
        {@page_title}
        <:subtitle :if={@device.own_name}>{@device.announced_name}</:subtitle>
      </.header>
      <section
        id="device-now"
        class="space-y-3 rounded-box border border-base-300 p-4 text-sm"
      >
        <div :if={!Home.reachable?(@device)} class="space-y-1"><.lost device={@device} /></div>
        <.controls device={@device} wanted={@wanted} rules={@rules} />
        <dl :if={@device.capabilities != []} class="divide-y divide-base-300">
          <div
            :for={capability <- Enum.reject(@device.capabilities, &control?/1)}
            id={"value-#{capability.key}"}
            class="flex flex-wrap items-baseline justify-between gap-x-4 py-2"
          >
            <dt>{Capability.name(capability.kind)}</dt>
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
        <p :if={uses(@rules, @device.id) != []} id="device-rules" class="flex flex-wrap gap-x-3">
          {gettext("Used by")}
          <.link
            :for={{id, number} <- uses(@rules, @device.id)}
            navigate={~p"/rules#rule-#{id}"}
            class="link"
          >
            {gettext("rule %{number}", number: number)}
          </.link>
        </p>
        <p :if={@device.capabilities == [] and Home.reachable?(@device)}>{gettext("Connected")}</p>
      </section>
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
        <div class="flex gap-2 pt-2">
          <.button variant="primary" phx-disable-with={gettext("Saving")}>{gettext("Save")}</.button>
          <.button navigate={~p"/#device-#{@device.id}"} class="btn btn-ghost">{gettext("Cancel")}</.button>
        </div>
      </.form>
    </Layouts.app>
    """
  end

  defp new, do: @new

  # The rules that set the device or look at it.
  defp uses(rules, device_id) do
    for {id, %{rule: rule, number: number}} <- Enum.sort_by(rules, &elem(&1, 1).number),
        device_id in Rule.devices(rule) or
          Enum.any?(rule.lines, &List.keymember?(Rule.reads(&1.if), device_id, 0)),
        do: {id, number}
  end
end
