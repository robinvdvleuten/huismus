defmodule Huismus.Rules.Runner do
  @moduledoc """
  Runs the rules that are on. Whenever something changes in the house, and
  every ten seconds for the clock, it asks `Huismus.Rules.Engine` what each
  rule wants, and sets the device when that is something else.

  A setting is finished when the device reports it. Until then it waits for a
  device that cannot be reached, and tries one that can again each minute, up
  to three times. What a rule remembers is written before its device is set,
  so a restart in between sets it again.
  """
  use GenServer

  require Logger

  import Ecto.Query

  alias Huismus.{Home, Repo, Rules}
  alias Huismus.Rules.{Decision, Engine, Rule, SavedRule}

  @tick_ms 10_000
  @retry_ms 60_000
  @attempts 3

  # A value that jumps around, or a device that changes what its own rule
  # reads, must not make a device switch all the time.
  @max_changes 5
  @changes_ms 60_000

  @kept_decisions 50

  # How far a device may report from what it was set to, as part of its range:
  # it rounds, and a curtain stops almost where it should.
  @tolerance 0.02

  @doc "Starts the runner. `:tick_ms` and `:retry_ms` are for tests."
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    Home.subscribe()
    Rules.subscribe()
    {:ok, tasks} = Task.Supervisor.start_link()

    state = %{
      tasks: tasks,
      tick_ms: Keyword.get(opts, :tick_ms, @tick_ms),
      retry_ms: Keyword.get(opts, :retry_ms, @retry_ms),
      running: %{}
    }

    state = load(state)

    running =
      Map.new(state.running, fn {id, run} ->
        {id, %{run | memory: Engine.restarted(run.memory)}}
      end)

    {:ok, %{state | running: running}, {:continue, :tick}}
  end

  @impl true
  def handle_continue(:tick, state), do: handle_info(:tick, state)

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.tick_ms)
    {:noreply, run(state)}
  end

  def handle_info(:rules_changed, state), do: {:noreply, state |> load() |> run()}
  def handle_info({:rule_ran, _id}, state), do: {:noreply, state}

  # The answer to a setting, or the crash of the process that waited for it.
  def handle_info({ref, answer}, state) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    {:noreply, answered(state, ref, answer)}
  end

  def handle_info({:DOWN, ref, :process, _pid, reason}, state),
    do: {:noreply, answered(state, ref, {:error, reason})}

  # Everything else is an event of Home.
  def handle_info(_home_event, state), do: {:noreply, run(state)}

  defp load(state) do
    running =
      for %{enabled: true} = saved <- Rules.list(), run = load(saved, state), into: %{} do
        {saved.id, run}
      end

    %{state | running: running}
  end

  defp load(saved, state) do
    case {Rule.parse(saved.rule), state.running[saved.id]} do
      {{:ok, rule}, run} when run != nil and saved.memory != nil ->
        %{run | rule: rule}

      {{:ok, rule}, _run} ->
        memory = if saved.memory, do: :erlang.binary_to_term(saved.memory), else: Engine.new()

        %{
          id: saved.id,
          rule: rule,
          memory: memory,
          # The setting that is on its way: its process, how often it was
          # tried, when to try again and what went wrong.
          task: nil,
          attempts: 0,
          retry_at: now(),
          error: nil,
          # What was sent last, until the device reports it.
          sent: nil,
          # When it changed what it wants, and whether that was too often.
          changes: [],
          waits: false
        }

      {{:error, reason}, _run} ->
        Logger.warning("rule #{saved.id} is off, as it cannot be read: #{inspect(reason)}")
        nil
    end
  end

  defp run(%{running: running} = state) when running == %{}, do: state

  defp run(state) do
    devices = Map.new(Home.devices(), &{&1.id, &1})

    world = %{
      values: values(devices),
      at: DateTime.utc_now(),
      time: NaiveDateTime.to_time(NaiveDateTime.local_now())
    }

    running =
      Map.new(state.running, fn {id, run} ->
        {id, run |> decide(world) |> deliver(devices, state)}
      end)

    %{state | running: running}
  end

  # A device that is missing or cannot be reached has no known values.
  defp values(devices) do
    for {id, %{available: true, status: :active} = device} <- devices,
        %{state: %{value: value}} = capability when value != nil <- device.capabilities,
        into: %{},
        do: {{id, capability.key}, value}
  end

  defp decide(run, world) do
    now = now()
    changes = Enum.filter(run.changes, &(now - &1 < @changes_ms))
    memory = Engine.decide(run.rule, run.memory, world)

    cond do
      memory == run.memory ->
        run

      memory.wanted == run.memory.wanted ->
        remember(run, memory)

      length(changes) >= @max_changes ->
        if not run.waits,
          do: Logger.warning("rule #{run.id} waits, as it changed too often in a minute")

        %{run | waits: true}

      true ->
        run = remember(run, memory)
        run = %{run | changes: [now | changes], attempts: 0, retry_at: now, error: nil}
        record(run, world)
        %{run | waits: false}
    end
  end

  defp deliver(%{task: task, memory: %{wanted: %{done: done}}} = run, _devices, _state)
       when task != nil or done,
       do: run

  defp deliver(run, devices, state) do
    device = devices[run.rule.device]
    set = run.memory.wanted.set

    cond do
      device == nil or not device.available or device.status != :active ->
        run

      # After another setting, what it reports may still be from before that.
      has?(device, set) and run.sent in [nil, set] ->
        finish(run, if(run.sent, do: "set", else: "already"))

      now() < run.retry_at ->
        run

      run.attempts >= @attempts ->
        Logger.warning("rule #{run.id} gave up on #{inspect(set)}: #{inspect(run.error)}")
        finish(run, if(run.error, do: "refused", else: "unconfirmed"))

      true ->
        Logger.info("rule #{run.id} sets #{device.name} to #{inspect(set)}")
        task = Task.Supervisor.async_nolink(state.tasks, Home, :command, [device.id, set])

        %{
          run
          | task: {task.ref, run.memory.wanted},
            attempts: run.attempts + 1,
            retry_at: now() + state.retry_ms,
            error: nil,
            sent: set
        }
    end
  end

  defp has?(device, set) do
    Enum.all?(set, fn {key, value} ->
      case Enum.find(device.capabilities, &(&1.key == key)) do
        %{state: %{value: reported}, kind: kind} -> same?(reported, value, kind)
        _ -> false
      end
    end)
  end

  defp same?(reported, value, kind) when is_number(reported) and is_number(value) do
    range = if kind.min && kind.max, do: kind.max - kind.min, else: 0
    abs(reported - value) <= max(range * @tolerance, kind.step || 0)
  end

  defp same?(reported, value, _kind), do: reported == value

  defp answered(state, ref, answer) do
    case Enum.find(state.running, fn {_id, run} -> match?({^ref, _wanted}, run.task) end) do
      {id, run} -> run(put_in(state.running[id], answer(%{run | task: nil}, run.task, answer)))
      nil -> state
    end
  end

  # An answer to something it no longer wants says nothing about what it does.
  defp answer(%{memory: %{wanted: wanted}} = run, {_ref, wanted}, answer) do
    case answer do
      :ok -> run
      # Not an attempt: it waits for the device.
      {:error, :unavailable} -> %{run | attempts: run.attempts - 1}
      {:error, reason} -> %{run | error: reason}
    end
  end

  defp answer(run, _task, _answer), do: run

  defp finish(run, result) do
    write(fn ->
      latest = from(d in Decision, where: d.rule_id == ^run.id, select: max(d.id))

      Repo.update_all(
        from(d in Decision, where: d.id in subquery(latest) and is_nil(d.result)),
        set: [result: result]
      )
    end)

    run = remember(run, Engine.done(run.memory))
    Rules.broadcast({:rule_ran, run.id})
    %{run | sent: nil}
  end

  defp remember(run, memory) do
    write(fn ->
      Repo.update_all(from(r in SavedRule, where: r.id == ^run.id),
        set: [memory: :erlang.term_to_binary(memory)]
      )
    end)

    %{run | memory: memory}
  end

  defp record(%{memory: %{wanted: wanted, lines: lines}} = run, world) do
    decision = %Decision{
      rule_id: run.id,
      at: DateTime.truncate(world.at, :second),
      line: if(wanted.line != :otherwise, do: wanted.line),
      set: wanted.set,
      lines: Map.new(lines, fn {id, line} -> {id, outcome(line)} end),
      values: values_read(run.rule, world),
      result: if(wanted.done, do: "left")
    }

    write(fn ->
      Repo.insert!(decision)
      of_rule = from(d in Decision, where: d.rule_id == ^run.id)
      kept = from(d in of_rule, order_by: [desc: d.id], limit: @kept_decisions, select: d.id)
      Repo.delete_all(from(d in of_rule, where: d.id not in subquery(kept)))
    end)

    Rules.broadcast({:rule_ran, run.id})
  end

  defp outcome(%{unknown_since: since}) when since != nil, do: "unknown"
  defp outcome(%{holds: holds}), do: if(holds, do: "holds", else: "not")

  defp values_read(rule, world) do
    rule
    |> Rule.reads()
    |> Enum.group_by(&elem(&1, 0), fn of -> {elem(of, 1), world.values[of]} end)
    |> Map.new(fn {device_id, values} -> {device_id, Map.new(values)} end)
  end

  # Without the database, such as on a full disk, the rules go on; only a
  # restart would then find them as they were before.
  defp write(fun) do
    fun.()
  rescue
    error in [Exqlite.Error, DBConnection.ConnectionError, Ecto.ConstraintError] ->
      Logger.error("a rule could not be written: #{Exception.message(error)}")
      nil
  end

  defp now, do: System.monotonic_time(:millisecond)
end
