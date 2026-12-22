defmodule Huismus.Rules.EngineTest do
  use ExUnit.Case, async: true

  alias Huismus.Rules.{Engine, Rule}

  @midnight ~U[2026-12-22 00:00:00Z]
  @humidity {"bath", "humidity"}
  @smoke {"alarm", "smoke"}
  @humid {:above, @humidity, 0.7, 0.1}

  defp rule(lines, otherwise \\ 0.2) do
    %Rule{
      device: "itho",
      keys: ["fan_speed"],
      lines: for({id, condition, speed} <- lines, do: line(id, condition, speed)),
      otherwise: otherwise && %{"fan_speed" => otherwise}
    }
  end

  defp line(id, condition, speed), do: %{id: id, if: condition, set: %{"fan_speed" => speed}}

  # `minute` is counted from midnight.
  defp decide(memory, rule, minute, values) do
    at = DateTime.add(@midnight, minute, :minute)
    Engine.decide(rule, memory, %{values: values, at: at, time: DateTime.to_time(at)})
  end

  # The winning line at each `{minute, values}`.
  defp winners(rule, steps, memory \\ Engine.new()) do
    {winners, _memory} =
      Enum.map_reduce(steps, memory, fn
        {minute, values}, memory ->
          memory = decide(memory, rule, minute, values)
          {memory.wanted.line, memory}

        :restart, memory ->
          {:restart, Engine.restarted(memory)}
      end)

    winners
  end

  test "holds from its threshold until the margin on the other side" do
    steps =
      for {humidity, minute} <- Enum.with_index([0.65, 0.72, 0.65, 0.55, 0.65]),
          do: {minute, %{@humidity => humidity}}

    assert winners(rule([{"a", @humid, 0.8}]), steps) ==
             [:otherwise, "a", "a", :otherwise, :otherwise]

    cold = {:below, @humidity, 0.4, 0.1}

    steps =
      for {humidity, minute} <- Enum.with_index([0.45, 0.35, 0.45, 0.55]),
          do: {minute, %{@humidity => humidity}}

    assert winners(rule([{"a", cold, 0.8}]), steps) == [:otherwise, "a", "a", :otherwise]
  end

  test "compares with another sensor" do
    living = {"living", "humidity"}
    wetter = rule([{"a", {:above, @humidity, {living, 0.15}, 0.05}, 0.8}])

    assert winners(wetter, [
             {0, %{@humidity => 0.6, living => 0.5}},
             {1, %{@humidity => 0.67, living => 0.5}},
             {2, %{@humidity => 0.62, living => 0.5}},
             {3, %{@humidity => 0.62, living => 0.55}}
           ]) == [:otherwise, "a", "a", :otherwise]
  end

  test "the first line that holds wins" do
    rule = rule([{"smoke", {:is, @smoke, true}, 0}, {"humid", @humid, 0.8}])

    assert winners(rule, [
             {0, %{@smoke => false, @humidity => 0.8}},
             {1, %{@smoke => true, @humidity => 0.8}},
             {2, %{@smoke => false, @humidity => 0.65}}
           ]) == ["humid", "smoke", "humid"]
  end

  test "asks to set the device once per winner, and leaves it alone after that" do
    rule = rule([{"a", @humid, 0.8}])
    memory = decide(Engine.new(), rule, 0, %{@humidity => 0.8})
    assert memory.wanted == %{line: "a", set: %{"fan_speed" => 0.8}, done: false}

    # Until the device took it.
    assert %{wanted: %{done: false}} = memory = decide(memory, rule, 1, %{@humidity => 0.8})
    memory = Engine.done(memory)
    assert %{wanted: %{done: true}} = memory = decide(memory, rule, 2, %{@humidity => 0.75})

    memory = decide(memory, rule, 3, %{@humidity => 0.5})
    assert memory.wanted == %{line: :otherwise, set: %{"fan_speed" => 0.2}, done: false}
  end

  test "without an otherwise it leaves the device as it is" do
    memory = decide(Engine.new(), rule([{"a", @humid, 0.8}], nil), 0, %{@humidity => 0.5})
    assert memory.wanted == %{line: :otherwise, set: nil, done: true}
  end

  test "is on between two times, also over midnight" do
    night = rule([{"a", {:between, ~T[23:00:00], ~T[07:00:00]}, 0.1}])
    day = rule([{"a", {:between, ~T[07:00:00], ~T[23:00:00]}, 0.1}])
    minutes = [0, 7 * 60 - 1, 7 * 60, 23 * 60 - 1, 23 * 60]

    assert winners(night, Enum.map(minutes, &{&1, %{}})) == [
             "a",
             "a",
             :otherwise,
             :otherwise,
             "a"
           ]

    assert winners(day, Enum.map(minutes, &{&1, %{}})) == [
             :otherwise,
             :otherwise,
             "a",
             "a",
             :otherwise
           ]
  end

  test "counts how long a condition lasts, over a restart, and starts over when it ends" do
    rule = rule([{"a", {:lasts, 15, @humid}, 0.8}])
    wet = %{@humidity => 0.8}

    assert winners(rule, [{0, wet}, {5, %{@humidity => 0.5}}, {10, wet}, {24, wet}, {25, wet}]) ==
             [:otherwise, :otherwise, :otherwise, :otherwise, "a"]

    assert winners(rule, [{0, wet}, :restart, {12, %{}}, {14, wet}, {15, wet}]) ==
             [:otherwise, :restart, :otherwise, :otherwise, "a"]
  end

  describe "a value that is not known" do
    test "keeps the line as it was for ten minutes, and then ends it" do
      rule = rule([{"a", @humid, 0.8}])
      wet = {0, %{@humidity => 0.8}}

      assert winners(rule, [wet, {1, %{}}, {10, %{}}, {11, %{}}]) == ["a", "a", "a", :otherwise]

      # Back between its thresholds, it still knows; after ten minutes it does not.
      between = %{@humidity => 0.65}
      assert winners(rule, [wet, {1, %{}}, {10, between}]) == ["a", "a", "a"]

      assert winners(rule, [wet, {1, %{}}, {11, %{}}, {12, between}]) == [
               "a",
               "a",
               :otherwise,
               :otherwise
             ]
    end

    test "counts from the start after a restart" do
      steps = [{0, %{@humidity => 0.8}}, {1, %{}}, :restart, {120, %{}}, {129, %{}}, {130, %{}}]

      assert winners(rule([{"a", @humid, 0.8}]), steps) ==
               ["a", "a", :restart, "a", "a", :otherwise]
    end

    test "decides all and any only when it matters" do
      closed = {:is, {"window", "open"}, false}
      values = %{@humidity => 0.8, {"window", "open"} => false}

      for {condition, known, winner} <- [
            {{:all, [@humid, closed]}, %{@humidity => 0.5}, :otherwise},
            {{:all, [@humid, closed]}, %{@humidity => 0.8}, "a"},
            {{:any, [@humid, closed]}, %{@humidity => 0.8}, "a"},
            {{:any, [@humid, closed]}, %{@humidity => 0.5}, "a"}
          ] do
        assert winners(rule([{"a", condition, 0.8}]), [{0, values}, {1, known}]) == ["a", winner]
      end

      # Every window sensor gone is not every window closed.
      assert winners(rule([{"a", {:all, [closed]}, 0.8}]), [{0, %{}}]) == [:otherwise]
    end
  end

  describe "a rule that is changed while it runs" do
    test "keeps what it knows of a line that moves" do
      living = {"living", "humidity"}
      values = %{@humidity => 0.65, living => 0.65}
      memory = decide(Engine.new(), rule([{"a", @humid, 0.8}]), 0, %{@humidity => 0.8})

      changed = rule([{"b", {:above, living, 0.7, 0.1}, 0.5}, {"a", @humid, 0.8}])
      steps = [{1, values}, {2, %{values | @humidity => 0.5}}]
      assert winners(changed, steps, memory) == ["a", :otherwise]
    end

    test "sets what the winning line sets now" do
      wet = %{@humidity => 0.8}
      memory = Engine.new() |> decide(rule([{"a", @humid, 0.8}]), 0, wet) |> Engine.done()

      memory = decide(memory, rule([{"a", @humid, 0.6}]), 1, wet)
      assert memory.wanted == %{line: "a", set: %{"fan_speed" => 0.6}, done: false}
    end

    test "starts over with a line whose condition changed" do
      memory = decide(Engine.new(), rule([{"a", @humid, 0.8}]), 0, %{@humidity => 0.8})
      changed = rule([{"a", {:above, @humidity, 0.75, 0.1}, 0.8}])
      assert winners(changed, [{1, %{@humidity => 0.7}}], memory) == [:otherwise]
    end
  end

  # Whole days with everything that goes wrong in a house. The same --seed
  # gives the same days.
  test "ends on the right line and never undoes a setting by hand" do
    seed = ExUnit.configuration()[:seed]

    faults =
      1..300
      |> Task.async_stream(&day({seed, &1, 0}), timeout: :infinity)
      |> Enum.flat_map(fn {:ok, faults} -> faults end)

    assert faults == []
  end

  @open {"door", "open"}
  @warm {"bath", "temperature"}
  @damp {"living", "humidity"}

  defp day(seed) do
    :rand.seed(:exsss, seed)

    rule =
      rule([
        {"smoke", {:is, @smoke, true}, 0.0},
        {"humid", {:any, [@humid, {:lasts, 15, {:above, @damp, 0.6, 0.1}}]}, 0.8},
        {"warm", {:all, [{:above, @warm, 25, 1}, {:is, @open, false}]}, 0.5}
      ])

    values = %{@smoke => false, @humidity => 0.55, @damp => 0.45, @warm => 22.0, @open => false}

    house = %{
      values: values,
      memory: Engine.new(),
      fan: nil,
      # Until which minute Huismus, the sensors and the fan are gone.
      off: 0,
      lost: 0,
      unreachable: 0,
      # What the house saw win, apart from what the engine remembers.
      line: nil,
      by_hand: false,
      faults: []
    }

    house = Enum.reduce(1..1440, house, &minute(&1, random(&2, &1), rule))

    # Then all is reachable and no value is between its thresholds.
    values = %{
      @smoke => chance(0.2),
      @humidity => Enum.random([0.4, 0.8]),
      @damp => Enum.random([0.4, 0.7]),
      @warm => Enum.random([20, 27]),
      @open => chance(0.5)
    }

    house = %{house | values: values, off: min(house.off, 1441), lost: 0, unreachable: 0}
    house = Enum.reduce(1441..1480, house, &minute(&1, &2, rule))

    {line, fan} =
      cond do
        values[@smoke] -> {"smoke", 0.0}
        values[@humidity] > 0.7 or values[@damp] > 0.6 -> {"humid", 0.8}
        values[@warm] > 25 and not values[@open] -> {"warm", 0.5}
        true -> {:otherwise, 0.2}
      end

    house.faults ++
      if(house.line != line, do: [{:wrong_line, seed, house.line, line}], else: []) ++
      if(not house.by_hand and house.fan != fan, do: [{:not_set, seed, house.fan, fan}], else: [])
  end

  defp random(house, now) do
    values = %{
      @smoke => if(house.values[@smoke], do: chance(0.9), else: chance(0.001)),
      @humidity => walk(house.values[@humidity], 0.04, 0.3, 0.95),
      @damp => walk(house.values[@damp], 0.04, 0.3, 0.95),
      @warm => walk(house.values[@warm], 0.6, 16, 30),
      @open => if(chance(0.02), do: not house.values[@open], else: house.values[@open])
    }

    house = %{house | values: values}
    house = if chance(0.01), do: %{house | lost: now + Enum.random(1..30)}, else: house
    house = if chance(0.01), do: %{house | unreachable: now + Enum.random(1..40)}, else: house

    house =
      if now >= house.off and chance(0.004),
        do: %{house | off: now + Enum.random(2..60)},
        else: house

    # By hand counts from when the rule was done with it.
    if now >= house.unreachable and chance(0.01),
      do: %{house | fan: 0.33, by_hand: house.memory.wanted != nil and house.memory.wanted.done},
      else: house
  end

  defp minute(now, %{off: off} = house, _rule) when now < off, do: house

  defp minute(now, house, rule) do
    # The sensors report again a little after the start.
    house =
      if now == house.off,
        do: %{house | memory: Engine.restarted(house.memory), lost: max(house.lost, now + 2)},
        else: house

    memory = decide(house.memory, rule, now, if(now < house.lost, do: %{}, else: house.values))
    line = memory.wanted.line
    house = %{house | memory: memory, by_hand: house.by_hand and line == house.line, line: line}

    if memory.wanted.done or now < house.unreachable do
      house
    else
      faults = if house.by_hand, do: [{:undid_hand, now} | house.faults], else: house.faults
      fan = memory.wanted.set["fan_speed"]
      %{house | fan: fan, memory: Engine.done(memory), faults: faults}
    end
  end

  defp chance(p), do: :rand.uniform() < p

  defp walk(value, step, low, high),
    do: (value + (:rand.uniform() - 0.5) * step) |> max(low) |> min(high)

  test "explains each condition, and since when it counts" do
    lasts = {:lasts, 5, {:is, @smoke, false}}
    rule = rule([{"a", {:all, [@humid, lasts, {:is, {"gone", "smoke"}, true}]}, 1}])
    world = &%{values: %{@humidity => &2, @smoke => false}, at: &1, time: ~T[00:00:00]}

    memory = Engine.decide(rule, Engine.new(), world.(@midnight, 0.75))
    # Below the threshold, but within its margin.
    later = world.(DateTime.add(@midnight, 3, :minute), 0.65)
    memory = Engine.decide(rule, memory, later)

    assert Engine.explain(hd(rule.lines), memory.lines["a"], later) == [
             %{if: @humid, holds: true, since: nil},
             %{if: lasts, holds: false, since: @midnight},
             %{if: {:is, {"gone", "smoke"}, true}, holds: :unknown, since: nil}
           ]
  end
end
