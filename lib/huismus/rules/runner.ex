defmodule Huismus.Rules.Runner do
  @moduledoc """
  Runs the rules that are on. Whenever something changes in the house, and
  every ten seconds for the clock, it asks `Huismus.Rules.Engine` what the
  rules want of each device, and sets those of which that changed.

  Publishes the live rules list, current engine memory, and per-device delivery
  status into an ETS table (`:huismus_rules_live`) so LiveViews read directly
  from memory without hitting SQLite on every sensor tick.

  Every device is set on its own, so that one that cannot be reached does not
  keep the others waiting. A setting is finished when the device reports it.
  Until then it waits for a device that cannot be reached, and tries one that
  can again each minute, up to three times. What is wanted is written before
  the device is set, so a restart in between sets it again.
  """
  use GenServer

  require Logger

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.{Decision, Engine, Rule}

  @table :huismus_rules_live
  @tick_ms 10_000
  @retry_ms 60_000
  @attempts 3

  # A value that jumps around, or a device that changes what its own rule
  # reads, must not make a device switch all the time.
  @max_changes 5
  @changes_ms 60_000

  @doc "How often the runner ticks for clock-based rules, in milliseconds."
  def tick_ms, do: @tick_ms

  @doc "Starts the runner. `:tick_ms`, `:retry_ms` and `:changes_ms` are for tests."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sets a device again, after it was changed by hand or did not answer."
  def resume(device_id), do: GenServer.cast(__MODULE__, {:resume, device_id})

  @doc "The cached rule list from ETS, falling back to the database if the runner is not started."
  def list do
    case ets_get(:saved) do
      {:ok, saved} -> saved
      :error -> Rules.list()
    end
  end

  @doc "The live engine memory from ETS, falling back to the database if the runner is not started."
  def memory do
    case ets_get(:memory) do
      {:ok, memory} -> memory
      :error -> Rules.memory()
    end
  end

  @doc "The set of device ids currently rate-limited by the runner."
  def rate_limited do
    case ets_get(:rate_limited) do
      {:ok, ids} -> ids
      :error -> MapSet.new()
    end
  end

  defp ets_get(key) do
    case :ets.whereis(@table) do
      :undefined ->
        :error

      tid ->
        case :ets.lookup(tid, key) do
          [{^key, value}] -> {:ok, value}
          [] -> :error
        end
    end
  end

  @impl true
  def init(opts) do
    :ets.new(@table, [:named_table, :protected, read_concurrency: true])
    Home.subscribe()
    Rules.subscribe()
    {:ok, tasks} = Task.Supervisor.start_link()

    state = %{
      tasks: tasks,
      tick_ms: Keyword.get(opts, :tick_ms, @tick_ms),
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      changes_ms: Keyword.get(opts, :changes_ms, @changes_ms),
      saved: [],
      rules: [],
      memory: Engine.restarted(Rules.memory()),
      deliveries: %{},
      when_tasks: %{}
    }

    state = state |> load() |> publish_snapshot()
    {:ok, state, {:continue, :tick}}
  end

  @impl true
  def handle_continue(:tick, state), do: handle_info(:tick, state)

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.tick_ms)
    {:noreply, run(state)}
  end

  def handle_info(:rules_changed, state) do
    # What the user changes does not count as changing too often.
    deliveries = Map.new(state.deliveries, fn {id, d} -> {id, %{d | changes: []}} end)
    state = %{state | deliveries: deliveries} |> load() |> run()
    Rules.broadcast_ran()
    {:noreply, state}
  end

  def handle_info(:rules_ran, state), do: {:noreply, state}

  def handle_info({ref, answer}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])

    case Map.pop(state.when_tasks, ref) do
      {nil, _rest} ->
        {:noreply, answered(state, ref, answer)}

      {decision_id, rest} ->
        Rules.finish_decision(decision_id, if(answer == :ok, do: "set", else: "refused"))
        {:noreply, %{state | when_tasks: rest}}
    end
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state) do
    case Map.pop(state.when_tasks, ref) do
      {nil, _rest} ->
        {:noreply, answered(state, ref, {:error, reason})}

      {decision_id, rest} ->
        Rules.finish_decision(decision_id, "refused")
        {:noreply, %{state | when_tasks: rest}}
    end
  end

  def handle_info({:state_changed, %{device_id: id, key: key, new: value, at: at}}, state) do
    state = trigger_when(state, id, key, value, at)
    {:noreply, run(state)}
  end

  def handle_info(_home_event, state), do: {:noreply, run(state)}

  @impl true
  def handle_cast({:resume, id}, state) do
    if state.memory.devices[id] do
      # The user asks for it, so it does not count as changing too often.
      state = change_delivery(state, id, &%{&1 | changes: []})
      {:noreply, run(state, Engine.again(state.memory, id))}
    else
      {:noreply, state}
    end
  end

  defp load(state) do
    saved = Rules.list()

    rules =
      for %{enabled: true} = entry <- saved, reduce: [] do
        acc ->
          case Rule.parse(entry.rule) do
            {:ok, rule} ->
              [{entry.id, rule} | acc]

            {:error, reason} ->
              Logger.warning("rule #{entry.id} is off, as it cannot be read: #{inspect(reason)}")
              acc
          end
      end
      |> Enum.reverse()

    %{state | saved: saved, rules: rules}
  end

  defp trigger_when(state, id, key, value, at) do
    matching =
      for {rule_id, %Rule{kind: :when, on: {{^id, ^key}, ^value}} = rule} <- state.rules,
          do: {rule_id, rule}

    if matching == [] do
      state
    else
      devices = Map.new(Home.devices(), &{&1.id, &1})
      world = Rules.world(Map.values(devices))
      known = Engine.known(world, state.memory).values

      Enum.reduce(matching, state, fn {rule_id, rule}, acc ->
        if rule.if == nil or Engine.holds_now?(rule.if, world, acc.memory) == true do
          values =
            rule
            |> Rule.all_reads()
            |> Enum.reduce(%{id => %{key => value}}, fn {d_id, d_key} = of, v_acc ->
              put_in(v_acc, [Access.key(d_id, %{}), d_key], known[of])
            end)

          run_when_actions(acc, rule_id, rule, devices, values, at)
        else
          acc
        end
      end)
    end
  end

  defp run_when_actions(state, rule_id, rule, devices, values, at) do
    Enum.reduce(rule.do, state, fn {target_id, actions}, acc ->
      device = devices[target_id]
      resolved = resolve_actions(actions, device)

      if Home.reachable?(device) do
        Logger.info("when rule #{rule_id} sets #{device.name} to #{inspect(resolved)}")

        decision =
          Rules.record_decision(Decision.new_when(target_id, rule_id, resolved, values, at))

        task = Task.Supervisor.async_nolink(acc.tasks, Home, :command, [target_id, resolved])
        %{acc | when_tasks: Map.put(acc.when_tasks, task.ref, decision.id)}
      else
        Rules.record_decision(
          Decision.new_when(target_id, rule_id, resolved, values, at, "refused")
        )

        acc
      end
    end)
  end

  defp resolve_actions(actions, device) do
    Map.new(actions, fn
      {key, :toggle} ->
        current =
          with %{} <- device,
               %{state: %{value: value}} <- Enum.find(device.capabilities, &(&1.key == key)) do
            value
          else
            _ -> nil
          end

        {key, current != true}

      pair ->
        pair
    end)
  end

  defp run(state), do: run(state, state.memory)

  defp run(state, before) do
    devices = Map.new(Home.devices(), &{&1.id, &1})
    world = Rules.world(Map.values(devices))

    state = decide(state, before, world)
    state = Enum.reduce(Map.keys(state.memory.devices), state, &deliver(&1, &2, devices))
    publish_snapshot(state)
  end

  defp decide(state, before, world) do
    now = now()
    memory = Engine.decide(state.rules, before, world)

    {waiting, changed} =
      for {id, wanted} <- memory.devices, wanted != before.devices[id] do
        delivery = delivery(state, id)
        {id, %{delivery | changes: Enum.filter(delivery.changes, &(now - &1 < state.changes_ms))}}
      end
      |> Enum.split_with(fn {_id, delivery} -> length(delivery.changes) >= @max_changes end)

    for {id, %{waits: false}} <- waiting,
        do: Logger.warning("device #{id} waits, as the rules changed it too often in a minute")

    # Such a device stays as it is wanted now, and is decided on again later.
    memory = %{
      memory
      | devices:
          Map.merge(memory.devices, Map.take(before.devices, Enum.map(waiting, &elem(&1, 0))))
    }

    waiting = Map.new(waiting, fn {id, delivery} -> {id, %{delivery | waits: true}} end)

    changed =
      Map.new(changed, fn {id, delivery} ->
        changes = [now | delivery.changes]
        fresh = %{attempts: 0, retry_at: now, error: nil, changes: changes, waits: false}
        {id, Map.merge(delivery, fresh)}
      end)

    decisions =
      for {id, _delivery} <- changed, do: Decision.new(id, state.rules, memory, world)

    if memory != state.memory, do: Rules.decided(memory, decisions)

    deliveries =
      state.deliveries
      |> Map.merge(waiting)
      |> Map.merge(changed)
      |> Map.filter(fn {id, d} ->
        Map.has_key?(memory.devices, id) or d.task != nil or d.waits
      end)

    %{state | memory: memory, deliveries: deliveries}
  end

  defp delivery(state, id) do
    Map.get(state.deliveries, id, %{
      task: nil,
      attempts: 0,
      retry_at: now(),
      error: nil,
      # What was sent last, until the device reports it.
      sent: nil,
      changes: [],
      waits: false
    })
  end

  defp change_delivery(state, id, fun),
    do: put_in(state.deliveries[id], fun.(delivery(state, id)))

  defp deliver(id, state, devices) do
    %{set: set, done: done} = wanted = state.memory.devices[id]
    delivery = delivery(state, id)
    device = devices[id]

    cond do
      done or delivery.task != nil ->
        state

      not Home.reachable?(device) ->
        state

      # After another setting, what it reports may still be from before that.
      Home.matches?(device, set) and delivery.sent in [nil, set] ->
        finish(state, id, if(delivery.sent, do: "set", else: "already"))

      now() < delivery.retry_at ->
        state

      delivery.attempts >= @attempts ->
        error = delivery.error
        Logger.warning("gave up on setting #{device.name} to #{inspect(set)}: #{inspect(error)}")
        finish(state, id, if(error, do: "refused", else: "unconfirmed"))

      true ->
        Logger.info("a rule sets #{device.name} to #{inspect(set)}")
        task = Task.Supervisor.async_nolink(state.tasks, Home, :command, [id, set])

        change_delivery(state, id, fn delivery ->
          %{
            delivery
            | task: {task.ref, wanted},
              attempts: delivery.attempts + 1,
              retry_at: now() + state.retry_ms,
              error: nil,
              sent: set
          }
        end)
    end
  end

  defp answered(state, ref, answer) do
    case Enum.find(state.deliveries, fn {_id, d} -> match?({^ref, _wanted}, d.task) end) do
      {id, %{task: {_ref, wanted}}} ->
        # An answer to something no longer wanted says nothing about what is.
        answer = if state.memory.devices[id] == wanted, do: answer, else: :ok
        state |> change_delivery(id, &answer(%{&1 | task: nil}, answer)) |> run()

      nil ->
        state
    end
  end

  defp answer(delivery, :ok), do: delivery
  # Not an attempt: it waits for the device.
  defp answer(delivery, {:error, :unavailable}), do: %{delivery | attempts: delivery.attempts - 1}
  defp answer(delivery, {:error, reason}), do: %{delivery | error: reason}

  defp finish(state, id, result) do
    memory = Engine.done(state.memory, id)
    Rules.finished(memory, id, result)
    change_delivery(%{state | memory: memory}, id, &%{&1 | sent: nil})
  end

  defp publish_snapshot(state) do
    rate_limited =
      for {id, %{waits: true}} <- state.deliveries, into: MapSet.new(), do: id

    :ets.insert(@table, [
      {:saved, state.saved},
      {:memory, state.memory},
      {:rate_limited, rate_limited}
    ])

    state
  end

  defp now, do: System.monotonic_time(:millisecond)
end
