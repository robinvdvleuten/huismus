defmodule Huismus.Rules.Engine do
  @moduledoc """
  Decides which line of a `Huismus.Rules.Rule` wins, and so what its device
  should be set to. It has no clock and no processes: everything it knows is
  in its arguments, and everything it must remember is in what it returns.

  It looks at how things are, not at what changed, so a missed event cannot
  leave it wrong. What is wanted changes only when another line wins or that
  line sets something else. Whoever sets the device by hand meanwhile is
  left alone.

  A value that is not known is not false. A line whose outcome is unknown
  stays as it was for 10 minutes; after that it does not hold and forgets
  what it knew, so a sensor that died does not leave the fan on high.
  """

  alias Huismus.Rules.Rule

  @unknown_seconds 10 * 60

  @doc "What a rule that never ran remembers."
  def new, do: %{wanted: nil, lines: %{}}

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
  `DateTime`, and the clock on the wall as a `Time`.

  In the returned memory, `wanted` is `%{line: id_or_:otherwise, set: values,
  done: false}` until `done/1`. Its `set` is nil when the device is to be
  left as it is.
  """
  def decide(%Rule{} = rule, memory, world) do
    lines = Map.new(rule.lines, &{&1.id, follow(&1, memory.lines[&1.id], world)})
    winner = Enum.find(rule.lines, %{id: :otherwise, set: rule.otherwise}, &lines[&1.id].holds)

    wanted =
      case memory.wanted do
        %{line: line, set: set} = wanted when line == winner.id and set == winner.set -> wanted
        _ -> %{line: winner.id, set: winner.set, done: winner.set == nil}
      end

    %{memory | wanted: wanted, lines: lines}
  end

  @doc "Remembers that the device took what is wanted."
  def done(memory), do: put_in(memory.wanted.done, true)

  @doc """
  Why a line holds or not: the outcome of each of its conditions, true,
  false or :unknown, with for a `lasts` since when it counts. `remembered` is
  what `decide/3` returned for the line in this same `world`.
  """
  def explain(%{if: {name, conditions}}, remembered, world) when name in [:all, :any] do
    for {condition, index} <- Enum.with_index(conditions),
        do: explain(condition, [index], remembered.seen, world)
  end

  def explain(%{if: condition}, remembered, world),
    do: [explain(condition, [], remembered.seen, world)]

  defp explain(condition, place, seen, world) do
    {holds, seen} = eval(condition, place, seen, world)
    since = if match?({:lasts, _minutes, _condition}, condition), do: seen[place]
    %{if: condition, holds: holds, since: since}
  end

  # Every line is followed, also below the one that wins, so that its margins
  # and times are right when its turn comes.
  defp follow(line, %{if: condition} = old, world) when condition == line.if do
    case eval(line.if, [], old.seen, world) do
      {:unknown, seen} ->
        since = old.unknown_since || world.at

        if DateTime.diff(world.at, since) < @unknown_seconds,
          do: %{old | seen: seen, unknown_since: since},
          else: %{old | holds: false, seen: %{}, unknown_since: since}

      {holds, seen} ->
        %{old | holds: holds, seen: seen, unknown_since: nil}
    end
  end

  # A new line, or one whose condition was changed.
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
    started = Time.compare(world.time, from) != :lt
    ended = Time.compare(world.time, to) != :lt
    over_midnight = Time.compare(from, to) == :gt
    {if(over_midnight, do: started or not ended, else: started and not ended), seen}
  end

  defp eval({:lasts, minutes, condition}, place, seen, world) do
    case eval(condition, [:if | place], seen, world) do
      {true, seen} ->
        seen = Map.put_new(seen, place, world.at)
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

  # How far a value is over its threshold, or nil when either is not known.
  defp over(of, {than, plus}, world) do
    with than when is_number(than) <- world.values[than],
         do: over(of, than + plus, world),
         else: (_ -> nil)
  end

  defp over(of, than, world) do
    with value when is_number(value) <- world.values[of], do: value - than, else: (_ -> nil)
  end
end
