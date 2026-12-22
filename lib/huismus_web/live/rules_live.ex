defmodule HuismusWeb.RulesLive do
  @moduledoc """
  Shows every rule: what it says, which line holds now and why, and what it
  did before.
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
    socket =
      case event do
        :rules_changed -> load_decisions(socket)
        {:rule_ran, _id} -> load_decisions(socket)
        _tick_or_home_event -> socket
      end

    {:noreply, load(socket)}
  end

  defp load_decisions(socket),
    do: assign(socket, decisions: Map.new(Rules.list(), &{&1.id, Rules.decisions(&1.id)}))

  defp load(socket) do
    devices = Home.devices()
    capabilities = Capability.index(devices)
    world = Rules.world(devices)

    assign(socket,
      world: world,
      capabilities: capabilities,
      can_set?: Enum.any?(capabilities, fn {_of, capability} -> capability.kind.settable end),
      rules: Enum.map(Rules.list(), &load(&1, world, devices))
    )
  end

  # What the engine decides here is what the runner decides on the same
  # event; what was wanted before says what the device was really set to.
  defp load(saved, world, devices) do
    case Rule.parse(saved.rule) do
      {:ok, rule} ->
        memory = Rules.memory(saved)
        device = Enum.find(devices, &(&1.id == rule.device))
        now = if saved.enabled, do: Engine.decide(rule, memory, world)
        %{saved: saved, rule: rule, wanted: memory.wanted, now: now, device: device}

      {:error, reason} ->
        %{saved: saved, rule: nil, reason: reason}
    end
  end

  @impl true
  def handle_event(event, %{"id" => id}, socket) do
    # Gone when it was just deleted on another page.
    if rule = Enum.find(socket.assigns.rules, &(to_string(&1.saved.id) == id)),
      do: change(event, rule.saved)

    {:noreply, socket}
  end

  defp change("toggle", saved), do: Rules.enable(saved, not saved.enabled)
  defp change("delete", saved), do: Rules.delete(saved)
  defp change("resume", saved), do: Rules.resume(saved.id)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash}>
      <.header>
        {gettext("Rules")}
        <:subtitle>
          {gettext("A rule keeps a device as you want it. The first line that holds decides.")}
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
      <p :if={@can_set? and @rules == []} class="text-sm text-base-content/70">
        {gettext("No rules yet.")}
      </p>
      <article
        :for={%{saved: saved} = item <- @rules}
        id={"rule-#{saved.id}"}
        class="space-y-4 rounded-box border border-base-300 p-4"
      >
        <%= if item.rule do %>
          <div class="flex items-start justify-between gap-4">
            <div>
              <h2 class="font-semibold">{target_text(item.rule, @capabilities)}</h2>
              <p id={"rule-#{saved.id}-status"} class="text-sm text-base-content/70">
                {status(item, List.first(@decisions[saved.id] || []), @capabilities)}
              </p>
            </div>
            <input
              type="checkbox"
              id={"rule-#{saved.id}-toggle"}
              class="toggle toggle-primary flex-none"
              checked={saved.enabled}
              phx-click="toggle"
              phx-value-id={saved.id}
              aria-label={gettext("On: %{rule}", rule: target_text(item.rule, @capabilities))}
            />
          </div>
          <.rule_lines
            id={"rule-#{saved.id}-lines"}
            rule={item.rule}
            memory={item.now}
            world={@world}
            capabilities={@capabilities}
          />
          <details
            :if={@decisions[saved.id] not in [nil, []]}
            id={"rule-#{saved.id}-decisions"}
            phx-mounted={JS.ignore_attributes("open")}
            class="text-sm"
          >
            <summary class="cursor-pointer">{gettext("What it did")}</summary>
            <ul class="mt-2 max-h-80 space-y-2 overflow-y-auto">
              <li :for={decision <- @decisions[saved.id]}>
                <span class="tabular-nums text-base-content/70">{local_time(decision.at)}</span>
                {decision_text(decision, item.rule, @capabilities)}
                <span class="block text-base-content/70">
                  {values_text(decision, @capabilities)}
                </span>
              </li>
            </ul>
          </details>
        <% else %>
          <h2 class="font-semibold">{gettext("A rule this version cannot read")}</h2>
          <p class="text-sm text-base-content/70">
            {gettext(
              "It is off and kept as it is. A newer Huismus may have made it. Reason: %{reason}",
              reason: inspect(item.reason)
            )}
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
          <.button :if={item.rule} navigate={~p"/rules/#{saved.id}"} class="btn btn-sm">
            {gettext("Change")}
          </.button>
          <.button
            :if={item.rule && resumable?(item)}
            phx-click="resume"
            phx-value-id={saved.id}
            class="btn btn-sm"
          >
            {gettext("Set again")}
          </.button>
          <.button
            phx-click="delete"
            phx-value-id={saved.id}
            data-confirm={gettext("Delete this rule and what it did? The device stays as it is.")}
            class="btn btn-sm btn-ghost"
          >
            {gettext("Delete")}
          </.button>
        </div>
      </article>
    </Layouts.app>
    """
  end

  # The device does not have what the rule set.
  defp resumable?(%{saved: %{enabled: true}, wanted: %{done: true, set: set}, device: device})
       when set != nil and device != nil,
       do: device.available and not Rules.has?(device, set)

  defp resumable?(_item), do: false

  defp status(%{saved: %{enabled: false}}, _latest, _capabilities), do: gettext("Off")
  defp status(%{wanted: nil}, _latest, _capabilities), do: gettext("Starting")

  defp status(%{wanted: wanted, now: now} = item, latest, capabilities) do
    value = wanted.set && set_text(item.rule, wanted.set, capabilities)
    reachable? = item.device != nil and item.device.available and item.device.status == :active

    cond do
      # For a moment, or for a minute when it changed too often.
      {now.wanted.line, now.wanted.set} != {wanted.line, wanted.set} ->
        gettext("About to change")

      wanted.set == nil ->
        gettext("Leaves the device as it is")

      not reachable? and not wanted.done ->
        gettext("Sets %{value} when the device can be reached", value: value)

      not wanted.done ->
        gettext("Setting %{value}", value: value)

      not reachable? ->
        gettext("Set to %{value}; the device cannot be reached now", value: value)

      not resumable?(item) ->
        gettext("Set to %{value}", value: value)

      latest != nil and latest.result == "refused" ->
        gettext("The device refused %{value}", value: value)

      latest != nil and latest.result == "unconfirmed" ->
        gettext("The device did not confirm %{value}", value: value)

      true ->
        gettext(
          "Changed to %{value} by someone or another app; stays so until another line holds",
          value: reported_text(item.rule, capabilities)
        )
    end
  end

  defp reported_text(rule, capabilities) do
    Enum.map_join(rule.keys, ", ", fn key ->
      %{kind: kind, value: value} = capabilities[{rule.device, key}]
      Capability.format(kind, value)
    end)
  end

  defp decision_text(decision, rule, capabilities) do
    value =
      if decision.set,
        do: set_text(rule, decision.set, capabilities),
        else: gettext("Leave it as it is")

    "#{value} · #{line_text(decision.line, rule)} · #{result_text(decision.result)}"
  end

  defp line_text(nil, _rule), do: gettext("otherwise")

  defp line_text(id, rule) do
    case Enum.find_index(rule.lines, &(&1.id == id)) do
      nil -> gettext("a line that is gone")
      index -> gettext("line %{number}", number: index + 1)
    end
  end

  defp result_text(nil), do: gettext("not finished")
  defp result_text("set"), do: gettext("done")
  defp result_text("already"), do: gettext("it was so already")
  defp result_text("left"), do: gettext("nothing to set")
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
