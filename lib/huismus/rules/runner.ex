defmodule Huismus.Rules.Runner do
  @moduledoc """
  Runs the rules that are on. Whenever something changes in the house, and
  every ten seconds for the clock, it asks `Huismus.Rules.Engine` what the
  rules want of each device, and sets those of which that changed.

  Every device is set on its own, so that one that cannot be reached does not
  keep the others waiting. A setting is finished when the device reports it.
  Until then it waits for a device that cannot be reached, and tries one that
  can again each minute, up to three times. What is wanted is written before
  the device is set, so a restart in between sets it again.
  """
  use GenServer

  require Logger

  import Ecto.Query

  alias Huismus.{Home, Repo, Rules}
  alias Huismus.Rules.{Decision, Engine, Memory, Rule}

  @tick_ms 10_000
  @retry_ms 60_000
  @attempts 3

  # A value that jumps around, or a device that changes what its own rule
  # reads, must not make a device switch all the time.
  @max_changes 5
  @changes_ms 60_000

  # Of each device.
  @kept_decisions 50

  @doc "Starts the runner. `:tick_ms`, `:retry_ms` and `:changes_ms` are for tests."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Sets a device again, after it was changed by hand or did not answer."
  def resume(device_id), do: GenServer.cast(__MODULE__, {:resume, device_id})

  @impl true
  def init(opts) do
    Home.subscribe()
    Rules.subscribe()
    {:ok, tasks} = Task.Supervisor.start_link()

    state = %{
      tasks: tasks,
      tick_ms: Keyword.get(opts, :tick_ms, @tick_ms),
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      changes_ms: Keyword.get(opts, :changes_ms, @changes_ms),
      rules: [],
      memory: Engine.restarted(Rules.memory()),
      # By device id, how far its setting is.
      deliveries: %{}
    }

    {:ok, load(state), {:continue, :tick}}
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
    {:noreply, %{state | deliveries: deliveries} |> load() |> run()}
  end

  def handle_info(:rules_ran, state), do: {:noreply, state}

  # The answer to a setting, or the crash of the process that waited for it.
  def handle_info({ref, answer}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, answered(state, ref, answer)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state),
    do: {:noreply, answered(state, ref, {:error, reason})}

  # Everything else is an event of Home.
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

    for %{enabled: true} = saved <- saved, {:error, reason} <- [Rule.parse(saved.rule)] do
      Logger.warning("rule #{saved.id} is off, as it cannot be read: #{inspect(reason)}")
    end

    %{state | rules: Rules.running(saved)}
  end

  defp run(state), do: run(state, state.memory)

  # `before` is what to decide from: what is remembered, or less.
  defp run(state, before) do
    devices = Map.new(Home.devices(), &{&1.id, &1})
    world = Rules.world(Map.values(devices))

    state = decide(state, before, world)
    Enum.reduce(Map.keys(state.memory.devices), state, &deliver(&1, &2, devices))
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

    known = Engine.known(world, memory)
    decisions = for {id, _delivery} <- changed, do: decision(id, memory, state.rules, known)
    if memory != state.memory, do: record(memory, decisions)

    deliveries = state.deliveries |> Map.merge(waiting) |> Map.merge(changed)
    %{state | memory: memory, deliveries: deliveries}
  end

  defp delivery(state, id) do
    Map.get(state.deliveries, id, %{
      # The setting that is on its way: its process, how often it was tried,
      # when to try again and what went wrong.
      task: nil,
      attempts: 0,
      retry_at: now(),
      error: nil,
      # What was sent last, until the device reports it.
      sent: nil,
      # When the rules changed what they want, and whether that was too often.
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

      device == nil or not device.available or device.status != :active ->
        state

      # After another setting, what it reports may still be from before that.
      Rules.has?(device, set) and delivery.sent in [nil, set] ->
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

    write(memory, fn ->
      latest = from(d in Decision, where: d.device_id == ^id, select: max(d.id))

      Repo.update_all(
        from(d in Decision, where: d.id in subquery(latest) and is_nil(d.result)),
        set: [result: result]
      )
    end)

    Rules.broadcast(:rules_ran)
    change_delivery(%{state | memory: memory}, id, &%{&1 | sent: nil})
  end

  defp decision(id, memory, rules, world) do
    wanted = memory.devices[id]
    {rule_id, line} = wanted.by || {nil, nil}

    values =
      for {_rule_id, rule} <- rules,
          line <- rule.lines,
          is_map_key(line.set, id),
          {device_id, key} = of <- Rule.reads(line.if),
          reduce: %{} do
        values ->
          Map.update(values, device_id, %{key => world.values[of]}, fn known ->
            Map.put(known, key, world.values[of])
          end)
      end

    %Decision{
      device_id: id,
      at: DateTime.truncate(world.at, :second),
      rule_id: rule_id,
      line: if(line != :otherwise, do: line),
      set: wanted.set,
      values: values,
      result: if(wanted.done, do: "left")
    }
  end

  defp record(memory, decisions) do
    write(memory, fn ->
      for decision <- decisions do
        Repo.insert!(decision)
        of_device = from(d in Decision, where: d.device_id == ^decision.device_id)

        kept =
          from d in of_device,
            order_by: [desc: d.id],
            limit: @kept_decisions,
            select: d.id

        Repo.delete_all(from(d in of_device, where: d.id not in subquery(kept)))
      end
    end)

    if decisions != [], do: Rules.broadcast(:rules_ran)
  end

  # The memory together with what came of it, so that neither is without the
  # other. Without the database, such as on a full disk, the rules go on; only
  # a restart would then find them as they were before.
  defp write(memory, fun) do
    Repo.transact(fn ->
      row = %Memory{id: 1, memory: :erlang.term_to_binary(memory)}
      Repo.insert!(row, on_conflict: {:replace, [:memory]}, conflict_target: :id)
      {:ok, fun.()}
    end)
  rescue
    error in [Exqlite.Error, DBConnection.ConnectionError] ->
      Logger.error("what the rules did could not be written: #{Exception.message(error)}")
  end

  defp now, do: System.monotonic_time(:millisecond)
end
