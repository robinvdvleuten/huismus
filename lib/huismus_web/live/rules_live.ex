defmodule HuismusWeb.RulesLive do
  @moduledoc """
  Shows every rule in the order in which they count: what it says, which line
  holds now and why, and how each of its devices is doing.
  """
  use HuismusWeb, :live_view

  import HuismusWeb.RuleComponents

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.{Decision, Engine, Rule, Runner}
  alias HuismusWeb.{Capability, Clock}

  # Times pass without an event.
  @tick_ms 10_000

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Home.subscribe()
      Rules.subscribe()
      :timer.send_interval(@tick_ms, :tick)
    end

    {:ok, socket |> assign(page_title: gettext("Rules")) |> load_decisions() |> load()}
  end

  @impl true
  def handle_info(:rules_changed, socket) do
    saved = Rules.list()
    {:noreply, socket |> load_decisions(saved) |> load(saved)}
  end

  def handle_info(:rules_ran, socket) do
    saved = Rules.live_list()
    {:noreply, socket |> load_decisions(saved) |> load(saved)}
  end

  def handle_info(_event, socket), do: {:noreply, load(socket, Rules.live_list())}

  defp load_decisions(socket, saved \\ Rules.live_list()) do
    devices = for {_id, item} <- index(saved), id <- Rule.devices(item.rule), do: id
    assign(socket, decisions: Map.new(devices, &{&1, Rules.decisions(&1)}))
  end

  defp load(socket, saved \\ Rules.live_list()) do
    devices = Home.devices()
    capabilities = Capability.index(devices)
    world = Rules.world(devices)
    memory = Rules.live_memory()

    assign(socket,
      world: world,
      capabilities: capabilities,
      devices: Map.new(devices, &{&1.id, &1}),
      can_set?: Enum.any?(capabilities, fn {_of, capability} -> capability.kind.settable end),
      saved: saved,
      rules: index(saved),
      # Live state straight from the Runner's ETS table (no SQLite read per tick).
      wanted: memory.devices,
      deliveries: Rules.live_deliveries(),
      now: Engine.decide(Rules.running(saved), memory, world)
    )
  end

  @impl true
  def handle_event("resume", %{"device" => id}, socket) do
    Runner.resume(id)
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
    <Layouts.app flash={@flash} page={:rules}>
      <.header>
        {@page_title}
        <:subtitle>
          {gettext(
            "Each device follows the first line that holds, from the top rule down. An “otherwise” counts when no line of any rule does."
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
        class="scroll-mt-4 space-y-4 rounded-box border border-base-300 p-4"
      >
        <%= if item = @rules[saved.id] do %>
          <div class="flex items-start justify-between gap-4">
            <h2 class="flex-1 font-semibold">
              <.link navigate={~p"/rules/#{saved.id}"} class="flex items-center gap-1">
                {number}. {devices_text(item.rule, @capabilities)}
                <.icon name="hero-chevron-right-mini" class="size-5 flex-none opacity-70" />
              </.link>
            </h2>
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
          <p :if={!saved.enabled} id={"rule-#{saved.id}-off"} class="text-sm">{gettext("Off")}</p>
          <ul
            :if={saved.enabled and statuses(saved.id, item.rule, assigns) != []}
            id={"rule-#{saved.id}-status"}
            class="space-y-2 rounded-box bg-base-200 p-3 text-sm"
          >
            <li
              :for={{id, text} <- statuses(saved.id, item.rule, assigns)}
              class="flex flex-wrap items-center gap-2"
            >
              <span>
                {if match?([_, _ | _], Rule.devices(item.rule)),
                  do: "#{device_text(id, @capabilities)}: #{text}",
                  else: text}
              </span>
              <button
                :if={resumable?(@wanted[id], @devices[id])}
                type="button"
                phx-click="resume"
                phx-value-device={id}
                class="btn"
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
                <span class="tabular-nums text-base-content/70">{Clock.local(decision.at)}</span>
                {decision_text(decision, saved.id, @rules, @capabilities)}
                <span class="block text-base-content/70">
                  {looked_at_text(decision, @capabilities)}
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
        <div :if={number > 1 or !item} class="flex flex-wrap justify-end gap-2">
          <.button :if={number > 1} phx-click="move_up" phx-value-id={saved.id} class="btn btn-ghost">
            {gettext("Move up")}
          </.button>
          <.button
            :if={!item}
            phx-click="delete"
            phx-value-id={saved.id}
            data-confirm={gettext("Delete this rule?")}
            class="btn btn-ghost"
          >
            {gettext("Delete")}
          </.button>
        </div>
      </article>
    </Layouts.app>
    """
  end

  defp resumable?(%{done: true, set: set}, device) when set != nil,
    do: Home.reachable?(device) and not Home.matches?(device, set)

  defp resumable?(_wanted, _device), do: false

  # Only of a device this rule decides on, and that does not have what the
  # rule wants: the lines say the rest.
  defp statuses(rule_id, rule, assigns) do
    for id <- Rule.devices(rule),
        %{by: {^rule_id, _line}} = now <- [assigns.now.devices[id]],
        text = status(id, assigns.wanted[id], now, assigns.devices[id], assigns),
        do: {id, text}
  end

  defp status(id, wanted, now, device, assigns) do
    value = values_text(id, now.set, assigns.capabilities)
    reachable? = Home.reachable?(device)
    delivery = assigns.deliveries[id]

    cond do
      match?(%{status: :rate_limited}, delivery) ->
        gettext("Waiting: changed too often in a minute. Next: %{value}", value: value)

      # For a moment before the runner handles the same event.
      wanted == nil or {now.by, now.set} != {wanted.by, wanted.set} ->
        gettext("About to set: %{value}", value: value)

      not reachable? and not wanted.done ->
        gettext("Waits until the device can be reached: %{value}", value: value)

      not wanted.done ->
        gettext("Setting: %{value}", value: value)

      not reachable? ->
        gettext("Cannot be reached. It was set before that.")

      not resumable?(wanted, device) ->
        nil

      true ->
        case {List.first(assigns.decisions[id] || []), reported_text(device, wanted.set)} do
          {%{result: "refused"}, _reported} ->
            gettext("The device refused: %{value}", value: value)

          {%{result: "unconfirmed"}, _reported} ->
            gettext("The device did not confirm: %{value}", value: value)

          # Such as the Itho after a restart, until its speed changes.
          {_decision, nil} ->
            gettext("Set before. The device has not said since what it has.")

          {_decision, reported} ->
            gettext(
              "Now: %{value}, changed by hand or another app. It stays so until another line decides.",
              value: reported
            )
        end
    end
  end

  defp reported_text(device, set) do
    texts =
      for %{key: key, kind: kind, state: %{value: value}} when value != nil <- device.capabilities,
          is_map_key(set, key),
          do: Capability.text(kind, value)

    if texts != [], do: Enum.join(texts, ", ")
  end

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
        else: "#{device_text(decision.device_id, capabilities)}: #{gettext("left as it is")}"

    [
      what,
      by_text(Decision.by(decision), rule_id, rules),
      decision.set && result_text(decision.result)
    ]
    |> Enum.filter(& &1)
    |> Enum.join(" · ")
  end

  defp result_text(nil), do: gettext("not finished")
  defp result_text("set"), do: gettext("done")
  defp result_text("already"), do: gettext("it was so already")
  defp result_text("unconfirmed"), do: gettext("not confirmed by the device")
  defp result_text("refused"), do: gettext("refused by the device")

  defp looked_at_text(decision, capabilities) do
    for {device_id, values} <- decision.values,
        {key, value} <- values,
        capability = capabilities[{device_id, key}] do
      "#{Capability.full_name(capability)} #{Capability.words(capability.kind, value)}"
    end
    |> Enum.sort()
    |> Enum.join(", ")
  end
end
