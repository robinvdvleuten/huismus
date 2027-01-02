defmodule Huismus.Rules.Engine do
  @moduledoc """
  Decides what each device should be set to, of all `Huismus.Rules.Rule`s
  together. It has no clock and no processes: everything it knows is in its
  arguments, and everything it must remember is in what it returns.

  It looks at how things are, not at what changed, so a missed event cannot
  leave it wrong. What is wanted of a device changes only when another line
  decides on it, or that line sets something else. Whoever sets the device by
  hand meanwhile is left alone.

  A value that is not known is not false. A line whose outcome is unknown
  stays as it was for 10 minutes; after that it does not hold and forgets
  what it knew, so a sensor that died does not leave the fan on high.

  An alarm is the exception, as one that burnt out has not ended. It stays on
  until its device reports that it is off, or no rule that is on reads it.
  """

  alias Huismus.Rules.Rule

  # The rules page and the README say ten minutes too.
  @unknown_seconds 10 * 60

  @doc "What is remembered before any rule ran."
  def new, do: %{lines: %{}, devices: %{}, alarms: []}

  @doc """
  What is left after Huismus was off: everything, but the time that values
  are unknown counts from the start.
  """
  def restarted(memory) do
    lines = Map.new(memory.lines, fn {id, line} -> {id, %{line | unknown_since: nil}} end)
    %{memory | lines: lines}
  end

  @doc """
  Decides again, now that the world is `%{values: values, at: at, time: time}`:
  the known values as `%{{device_id, key} => value}`, the moment as a
  `DateTime`, and the clock on the wall as a `Time`. Its `alarms` are the
  `{device_id, key}` of the latching alarms that are on. `rules` are those
  that are on, as `[{rule_id, rule}]` from the first to the last.

  In the returned memory, `lines` has every line by `{rule_id, line_id}`:
  whether it `holds`, and `unknown_since` when that rests on what was known
  before. Its `devices` has what is wanted of every device that a rule names:
  `%{by: by, set: values, done: false}` until `done/2`. There `by` is the
  line that decided, `{rule_id, :otherwise}`, or nil when nothing did. Then
  `set` is nil too, and the device is left as it is. `alarms` has the alarms
  that count as on, see `known/2`.
  """
  def decide(rules, memory, world) do
    while_rules = while_only(rules)
    alarms = alarms(while_rules, memory.alarms, world)
    world = known(world, %{alarms: alarms})

    lines =
      for {rule_id, rule} <- while_rules, line <- rule.lines, into: %{} do
        id = {rule_id, line.id}
        {id, follow(line, memory.lines[id], world)}
      end

    devices =
      for {_rule_id, rule} <- while_rules,
          device <- Rule.devices(rule),
          into: %{},
          do: {device, wanted(memory.devices[device], winner(device, while_rules, lines))}

    %{lines: lines, devices: devices, alarms: alarms}
  end

  defp while_only(rules), do: Enum.filter(rules, fn {_id, rule} -> rule.kind == :while end)

  defp alarms(rules, before, world) do
    read = for {_rule_id, rule} <- rules, line <- rule.lines, of <- Rule.reads(line.if), do: of
    for of <- Enum.uniq(before ++ world.alarms), of in read, world.values[of] != false, do: of
  end

  @doc "`world` with the alarms in `memory` that are not known any more, but count as on."
  def known(world, memory),
    do: %{world | values: Map.merge(Map.new(memory.alarms, &{&1, true}), world.values)}

  @doc """
  Everything in `rules` that can decide on `device`, in the order in which it
  gets its turn, as `[{by, condition, set}]`. The condition of an otherwise is
  `:otherwise`.

  Every otherwise comes after every line, so that one does not keep the rules
  below it from their turn.
  """
  def turns(rules, device) do
    while_rules = while_only(rules)

    lines =
      for {rule_id, rule} <- while_rules,
          line <- rule.lines,
          do: {{rule_id, line.id}, line.if, line.set[device]}

    otherwise =
      for {rule_id, rule} <- while_rules,
          do: {{rule_id, :otherwise}, :otherwise, rule.otherwise[device]}

    for {_by, _condition, set} = turn when set != nil <- lines ++ otherwise, do: turn
  end

  defp winner(device, rules, lines) do
    Enum.find_value(turns(rules, device), {nil, nil}, fn {by, condition, set} ->
      if condition == :otherwise or lines[by].holds, do: {by, set}
    end)
  end

  defp wanted(%{by: by, set: set} = wanted, {by, set}), do: wanted
  defp wanted(_wanted, {by, set}), do: %{by: by, set: set, done: set == nil}

  @doc "Remembers that `device` took what is wanted of it."
  def done(memory, device), do: put_in(memory.devices[device].done, true)

  @doc "Forgets what was wanted of `device`, so that it is set again."
  def again(memory, device), do: %{memory | devices: Map.delete(memory.devices, device)}

  @doc """
  Why the `line` of a rule holds or not: the outcome of each of its
  conditions, true, false or :unknown, with for a `lasts` since when it
  counts. `memory` is what `decide/3` returned for this same `world`. It has
  nothing of a rule that is off.
  """
  def explain(rule_id, line, memory, world) do
    world = known(world, memory)
    seen = if remembered = memory.lines[{rule_id, line.id}], do: remembered.seen, else: %{}

    case line.if do
      {name, conditions} when name in [:all, :any] ->
        for {condition, index} <- Enum.with_index(conditions),
            do: outcome(condition, [index], seen, world)

      condition ->
        [outcome(condition, [], seen, world)]
    end
  end

  @doc """
  Evaluates a guard condition instantaneously (no hysteresis or `lasts` state).
  Returns `true`, `false`, or `:unknown`.
  """
  def holds_now?(condition, world, memory \\ new()) do
    world = known(world, memory)
    {holds, _seen} = eval(condition, [], %{}, world)
    holds
  end

  @doc """
  Explains a standalone guard condition (for a `when` rule) against `world`
  and `memory`, using the same outcome shape as `explain/4`.
  """
  def explain_condition(nil, _memory, _world), do: []

  def explain_condition(condition, memory, world) do
    world = known(world, memory)

    case condition do
      {name, conditions} when name in [:all, :any] ->
        for {item, index} <- Enum.with_index(conditions),
            do: outcome(item, [index], %{}, world)

      single ->
        [outcome(single, [], %{}, world)]
    end
  end

  defp outcome(condition, place, seen, world) do
    {holds, seen} = eval(condition, place, seen, world)
    since = if match?({:lasts, _minutes, _condition}, condition), do: seen[place]
    %{if: condition, holds: holds, since: since}
  end

  # Every line is followed, also below one that wins, so that its margins and
  # times are right when its turn comes.
  defp follow(line, %{if: condition} = old, world) when condition == line.if do
    case eval(line.if, [], old.seen, world) do
      {:unknown, seen} ->
        since = earliest(old.unknown_since || world.at, world.at)

        if DateTime.diff(world.at, since) < @unknown_seconds,
          do: %{old | seen: seen, unknown_since: since},
          else: %{old | holds: false, seen: %{}, unknown_since: since}

      {holds, seen} ->
        %{old | holds: holds, seen: seen, unknown_since: nil}
    end
  end

  defp follow(line, _old, world),
    do: follow(line, %{if: line.if, holds: false, seen: %{}, unknown_since: nil}, world)

  # `seen` has, by the place of a condition in its line, whether a threshold
  # was passed and since when a `lasts` holds.
  defp eval({:above, of, than, margin}, place, seen, world),
    do: threshold(over(of, than, world), margin, place, seen)

  defp eval({:below, of, than, margin}, place, seen, world) do
    over = over(of, than, world)
    threshold(over && -over, margin, place, seen)
  end

  defp eval({:is, of, value}, _place, seen, world) do
    case world.values[of] do
      nil -> {:unknown, seen}
      known -> {known == value, seen}
    end
  end

  defp eval({:between, from, to}, _place, seen, world) do
    case {resolve_bound(from, world), resolve_bound(to, world)} do
      {nil, _} ->
        {:unknown, seen}

      {_, nil} ->
        {:unknown, seen}

      {same, same} ->
        {false, seen}

      {from, to} ->
        started = Time.compare(world.time, from) != :lt
        ended = Time.compare(world.time, to) != :lt
        over_midnight = Time.compare(from, to) == :gt
        {if(over_midnight, do: started or not ended, else: started and not ended), seen}
    end
  end

  defp eval({:days, days}, _place, seen, world) do
    date = Map.get_lazy(world, :date, fn -> DateTime.to_date(world.at) end)
    {day_key(date) in days, seen}
  end

  defp eval({:lasts, minutes, condition}, place, seen, world) do
    case eval(condition, [:if | place], seen, world) do
      {true, seen} ->
        seen = Map.put(seen, place, earliest(seen[place] || world.at, world.at))
        {DateTime.diff(world.at, seen[place]) >= minutes * 60, seen}

      {false, seen} ->
        {false, Map.delete(seen, place)}

      unknown ->
        unknown
    end
  end

  defp eval({:all, conditions}, place, seen, world) do
    {results, seen} = eval_each(conditions, place, seen, world)

    cond do
      false in results -> {false, seen}
      :unknown in results -> {:unknown, seen}
      true -> {true, seen}
    end
  end

  defp eval({:any, conditions}, place, seen, world) do
    {results, seen} = eval_each(conditions, place, seen, world)

    cond do
      true in results -> {true, seen}
      :unknown in results -> {:unknown, seen}
      true -> {false, seen}
    end
  end

  # A clock that was set back must not leave a start in the future.
  defp earliest(since, now), do: Enum.min([since, now], DateTime)

  defp eval_each(conditions, place, seen, world) do
    conditions
    |> Enum.with_index()
    |> Enum.map_reduce(seen, fn {condition, index}, seen ->
      eval(condition, [index | place], seen, world)
    end)
  end

  defp threshold(nil, _margin, _place, seen), do: {:unknown, seen}

  defp threshold(over, margin, place, seen) do
    passed =
      cond do
        over > 0 -> true
        over < -margin -> false
        true -> Map.get(seen, place, false)
      end

    {passed, Map.put(seen, place, passed)}
  end

  defp over(of, {than, plus}, world) do
    with than when is_number(than) <- world.values[than],
         do: over(of, than + plus, world),
         else: (_ -> nil)
  end

  defp over(of, than, world) do
    with value when is_number(value) <- world.values[of], do: value - than, else: (_ -> nil)
  end

  defp resolve_bound(%Time{} = time, _world), do: time

  defp resolve_bound({:sun, event, offset}, world) do
    case world[:sun] && world.sun[event] do
      %Time{} = time -> Huismus.Sun.shift_time(time, offset)
      _ -> nil
    end
  end

  defp day_key(date) do
    case Date.day_of_week(date) do
      1 -> "mon"
      2 -> "tue"
      3 -> "wed"
      4 -> "thu"
      5 -> "fri"
      6 -> "sat"
      7 -> "sun"
    end
  end
end
