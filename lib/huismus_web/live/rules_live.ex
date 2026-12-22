defmodule HuismusWeb.RulesLive do
  @moduledoc """
  Shows every rule in the order in which they count: what it says, which line
  holds now and why, and how each of its devices is doing.
  """
  use HuismusWeb, :live_view

  import HuismusWeb.RuleComponents

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.{Engine, Rule}
  alias HuismusWeb.Capability

  # Times pass without an event.
  @tick_ms 10_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Home.subscribe()
      Rules.subscribe()
      :timer.send_interval(@tick_ms, :tick)
    end

    {:ok, socket |> load_decisions() |> load()}
  end

  @impl true
  def handle_info(event, socket) do
    socket = if event in [:rules_changed, :rules_ran], do: load_decisions(socket), else: socket
    {:noreply, load(socket)}
  end

  defp load_decisions(socket) do
    devices = for {_id, item} <- index(Rules.list()), id <- Rule.devices(item.rule), do: id
    assign(socket, decisions: Map.new(devices, &{&1, Rules.decisions(&1)}))
  end

  defp load(socket) do
    devices = Home.devices()
    capabilities = Capability.index(devices)
    world = Rules.world(devices)
    saved = Rules.list()
    memory = Rules.memory()

    assign(socket,
      world: world,
      capabilities: capabilities,
      devices: Map.new(devices, &{&1.id, &1}),
      can_set?: Enum.any?(capabilities, fn {_of, capability} -> capability.kind.settable end),
      saved: saved,
      rules: index(saved),
      # What the engine decides here is what the runner decides on the same
      # event; what was wanted before says what a device was really set to.
      wanted: memory.devices,
      now: Engine.decide(Rules.running(saved), memory, world)
    )
  end

  @impl true
  def handle_event("resume", %{"device" => id}, socket) do
    Rules.resume(id)
    {:noreply, socket}
  end

  def handle_event(event, %{"id" => id}, socket) do
    # Gone when it was just deleted on another page.
    if saved = Enum.find(Rules.list(), &(to_string(&1.id) == id)), do: change(event, saved)
    {:noreply, socket}
  end

  defp change("toggle", saved), do: Rules.enable(saved, not saved.enabled)
  defp change("move_up", saved), do: Rules.move_up(saved)
  defp change("delete", saved), do: Rules.delete(saved)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header>
        {gettext("Rules")}
        <:subtitle>
          {gettext(
            "Each device follows the first line that holds and sets it, from the top rule down. An “otherwise” only counts when no line of any rule does."
          )}
        </:subtitle>
        <:actions>
          <.button :if={@can_set?} navigate={~p"/rules/new"} variant="primary">
            {gettext("New rule")}
          </.button>
        </:actions>
      </.header>
      <p :if={!@can_set?} class="text-sm text-base-content/70">
        {gettext("There is no device yet that a rule can set.")}
        <.link navigate={~p"/integrations"} class="link">{gettext("Add one under Integrations.")}</.link>
      </p>
      <p :if={@can_set? and @saved == []} class="text-sm text-base-content/70">
        {gettext("No rules yet.")}
      </p>
      <article
        :for={{saved, number} <- Enum.with_index(@saved, 1)}
        id={"rule-#{saved.id}"}
        class="space-y-4 rounded-box border border-base-300 p-4"
      >
        <%= if item = @rules[saved.id] do %>
          <div class="flex items-start justify-between gap-4">
            <h2 class="font-semibold">{number}. {devices_text(item.rule, @capabilities)}</h2>
            <input
              type="checkbox"
              id={"rule-#{saved.id}-toggle"}
              class="toggle toggle-primary flex-none"
              checked={saved.enabled}
              phx-click="toggle"
              phx-value-id={saved.id}
              aria-label={gettext("On: %{rule}", rule: devices_text(item.rule, @capabilities))}
            />
          </div>
          <ul id={"rule-#{saved.id}-status"} class="space-y-1 text-sm">
            <li :if={!saved.enabled}>{gettext("Off")}</li>
            <li
              :for={id <- Rule.devices(item.rule)}
              :if={saved.enabled}
              class="flex flex-wrap items-center gap-2"
            >
              <span>
                {device_text(id, @capabilities)}: {status(id, assigns)}
                <span class="text-base-content/70">
                  ({by_text(@wanted[id] && @wanted[id].by, saved.id, @rules)})
                </span>
              </span>
              <button
                :if={resumable?(@wanted[id], @devices[id])}
                type="button"
                phx-click="resume"
                phx-value-device={id}
                class="btn btn-xs"
              >
                {gettext("Set again")}
              </button>
            </li>
          </ul>
          <.rule_lines
            id={"rule-#{saved.id}-lines"}
            rule_id={saved.id}
            rules={@rules}
            memory={@now}
            world={@world}
            capabilities={@capabilities}
          />
          <details
            :if={decisions(item.rule, @decisions) != []}
            id={"rule-#{saved.id}-decisions"}
            phx-mounted={JS.ignore_attributes("open")}
            class="text-sm"
          >
            <summary class="cursor-pointer">{gettext("What happened")}</summary>
            <ul class="mt-2 max-h-80 space-y-2 overflow-y-auto">
              <li :for={decision <- decisions(item.rule, @decisions)}>
                <span class="tabular-nums text-base-content/70">{local_time(decision.at)}</span>
                {decision_text(decision, saved.id, @rules, @capabilities)}
                <span class="block text-base-content/70">
                  {values_text(decision, @capabilities)}
                </span>
              </li>
            </ul>
          </details>
        <% else %>
          <h2 class="font-semibold">
            {number}. {gettext("A rule this version cannot read")}
          </h2>
          <p class="text-sm text-base-content/70">
            {gettext("It is off and kept as it is. A newer Huismus may have made it.")}
          </p>
          <details
            id={"rule-#{saved.id}-json"}
            phx-mounted={JS.ignore_attributes("open")}
            class="text-sm"
          >
            <summary class="cursor-pointer">{gettext("Show it")}</summary>
            <pre class="mt-2 overflow-x-auto">{Jason.encode!(saved.rule, pretty: true)}</pre>
          </details>
        <% end %>
        <div class="flex flex-wrap gap-2">
          <.button :if={item} navigate={~p"/rules/#{saved.id}"} class="btn btn-sm">
            {gettext("Change")}
          </.button>
          <.button :if={number > 1} phx-click="move_up" phx-value-id={saved.id} class="btn btn-sm">
            {gettext("Move up")}
          </.button>
          <.button
            phx-click="delete"
            phx-value-id={saved.id}
            data-confirm={
              gettext(
                "Delete this rule? Its devices stay as they are, unless another rule sets them."
              )
            }
            class="btn btn-sm btn-ghost"
          >
            {gettext("Delete")}
          </.button>
        </div>
      </article>
    </Layouts.app>
    """
  end

  # The device does not have what a rule set.
  defp resumable?(%{done: true, set: set}, device) when set != nil and device != nil,
    do: device.available and not Rules.has?(device, set)

  defp resumable?(_wanted, _device), do: false

  defp status(id, %{wanted: wanted, now: now, devices: devices} = assigns) do
    if wanted[id],
      do: status(id, wanted[id], now.devices[id], devices[id], assigns),
      else: gettext("Starting")
  end

  defp status(id, wanted, now, device, assigns) do
    value = wanted.set && values_text(id, wanted.set, assigns.capabilities)
    reachable? = device != nil and device.available and device.status == :active

    cond do
      # For a moment, or for a minute when it changed too often.
      now == nil or {now.by, now.set} != {wanted.by, wanted.set} ->
        gettext("About to change")

      wanted.set == nil ->
        gettext("Left as it is")

      not reachable? and not wanted.done ->
        gettext("Sets %{value} when the device can be reached", value: value)

      not wanted.done ->
        gettext("Setting %{value}", value: value)

      not reachable? ->
        gettext("Set to %{value}; the device cannot be reached now", value: value)

      not resumable?(wanted, device) ->
        gettext("Set to %{value}", value: value)

      true ->
        case List.first(assigns.decisions[id] || []) do
          %{result: "refused"} ->
            gettext("The device refused %{value}", value: value)

          %{result: "unconfirmed"} ->
            gettext("The device did not confirm %{value}", value: value)

          _ ->
            gettext(
              "Changed to %{value} by someone or another app; stays so until another line decides",
              value: reported_text(id, wanted.set, assigns.capabilities)
            )
        end
    end
  end

  defp values_text(id, set, capabilities) do
    Enum.map_join(set, ", ", fn {key, value} ->
      case capabilities[{id, key}] do
        nil -> inspect(value)
        capability -> Capability.exact(capability.kind, value)
      end
    end)
  end

  defp reported_text(id, set, capabilities) do
    Enum.map_join(set, ", ", fn {key, _value} ->
      %{kind: kind, value: value} = capabilities[{id, key}]
      Capability.format(kind, value)
    end)
  end

  # Of all its devices together.
  defp decisions(rule, decisions) do
    rule
    |> Rule.devices()
    |> Enum.flat_map(&Map.get(decisions, &1, []))
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.take(50)
  end

  defp decision_text(decision, rule_id, rules, capabilities) do
    what =
      if decision.set,
        do: set_text(decision.device_id, decision.set, capabilities),
        else: "#{device_text(decision.device_id, capabilities)} · #{gettext("left as it is")}"

    by = if decision.rule_id, do: {decision.rule_id, decision.line || :otherwise}

    [what, by_text(by, rule_id, rules), decision.set && result_text(decision.result)]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp result_text(nil), do: gettext("not finished")
  defp result_text("set"), do: gettext("done")
  defp result_text("already"), do: gettext("it was so already")
  defp result_text("unconfirmed"), do: gettext("not confirmed by the device")
  defp result_text("refused"), do: gettext("refused by the device")

  defp values_text(decision, capabilities) do
    for {device_id, values} <- decision.values,
        {key, value} <- values,
        capability = capabilities[{device_id, key}] do
      "#{capability.device} · #{capability.name} #{Capability.format(capability.kind, value)}"
    end
    |> Enum.sort()
    |> Enum.join(", ")
  end
end
