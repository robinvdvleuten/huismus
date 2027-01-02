defmodule Huismus.Rules.EngineTest do
  use ExUnit.Case, async: true

  alias Huismus.Rules.{Engine, Rule}

  @midnight ~U[2026-12-22 00:00:00Z]
  @humidity {"bath", "humidity"}
  @smoke {"alarm", "smoke"}
  @humid {:above, @humidity, 0.7, 0.1}

  # One rule for one device, for what is not about several.
  defp rule(lines, otherwise \\ 0.2) do
    %Rule{
      lines: for({id, condition, speed} <- lines, do: line(id, condition, fan(speed))),
      otherwise: if(otherwise, do: fan(otherwise), else: %{})
    }
  end

  defp fan(speed), do: %{"fan" => %{"fan_speed" => speed}}
  defp curtain(position), do: %{"curtain" => %{"position" => position}}
  defp line(id, condition, set), do: %{id: id, if: condition, set: set}

  # `minute` is counted from midnight.
  defp world(minute, values) do
    at = DateTime.add(@midnight, minute, :minute)
    alarms = if values[@smoke], do: [@smoke], else: []
    %{values: values, alarms: alarms, at: at, time: DateTime.to_time(at)}
  end

  defp decide(memory, rules, minute, values),
    do: Engine.decide(rules(rules), memory, world(minute, values))

  defp rules(%Rule{} = rule), do: [{1, rule}]
  defp rules(rules), do: rules

  # The line that decides on `device` at each `{minute, values}`.
  defp winners(rules, steps, memory \\ Engine.new(), device \\ "fan") do
    {winners, _memory} =
      Enum.map_reduce(steps, memory, fn
        {minute, values}, memory ->
          memory = decide(memory, rules, minute, values)
          {by(memory, device), memory}

        :restart, memory ->
          {:restart, Engine.restarted(memory)}
      end)

    winners
  end

  # Without the rule, which is always the first in these tests.
  defp by(memory, device) do
    with {1, line} <- memory.devices[device].by, do: line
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
    assert memory.devices["fan"] == %{by: {1, "a"}, set: %{"fan_speed" => 0.8}, done: false}

    # Until the device took it.
    memory = decide(memory, rule, 1, %{@humidity => 0.8})
    refute memory.devices["fan"].done
    memory = memory |> Engine.done("fan") |> decide(rule, 2, %{@humidity => 0.75})
    assert memory.devices["fan"].done

    # Or when the user asks for it.
    again = memory |> Engine.again("fan") |> decide(rule, 2, %{@humidity => 0.75})
    assert again.devices["fan"] == %{by: {1, "a"}, set: %{"fan_speed" => 0.8}, done: false}

    memory = decide(memory, rule, 3, %{@humidity => 0.5})

    assert memory.devices["fan"] ==
             %{by: {1, :otherwise}, set: %{"fan_speed" => 0.2}, done: false}
  end

  test "without an otherwise it leaves the device as it is" do
    memory = decide(Engine.new(), rule([{"a", @humid, 0.8}], nil), 0, %{@humidity => 0.5})
    assert memory.devices["fan"] == %{by: nil, set: nil, done: true}
  end

  describe "several devices and rules" do
    @night {:between, ~T[23:00:00], ~T[07:00:00]}
    @noon 12 * 60

    defp house do
      [
        {1, %Rule{lines: [line("a", {:is, @smoke, true}, both(0, 1))], otherwise: %{}}},
        {2, rule([{"a", @humid, 0.8}])},
        {3, %Rule{lines: [line("a", @night, both(0.1, 0))], otherwise: %{}}}
      ]
    end

    defp both(speed, position), do: Map.merge(fan(speed), curtain(position))

    defp wanted(memory), do: Map.new(memory.devices, fn {id, wanted} -> {id, wanted.set} end)

    test "each device follows the first line that holds and sets it" do
      for {minute, smoke, humidity, set} <- [
            {0, true, 0.8, both(0, 1)},
            # The rule for the fan says nothing of the curtain, so the night does.
            {0, false, 0.8, both(0.8, 0)},
            # The otherwise of the rule above does not keep the night from it.
            {0, false, 0.5, both(0.1, 0)},
            {@noon, false, 0.5, Map.put(fan(0.2), "curtain", nil)},
            {@noon, true, 0.5, both(0, 1)}
          ] do
        values = %{@smoke => smoke, @humidity => humidity}
        assert Engine.new() |> decide(house(), minute, values) |> wanted() == set
      end
    end

    test "sets only the device for which another line decides" do
      dry = %{@smoke => false, @humidity => 0.5}
      memory = decide(Engine.new(), house(), 0, dry)
      memory = memory |> Engine.done("fan") |> Engine.done("curtain")

      memory = decide(memory, house(), 1, %{dry | @humidity => 0.8})
      assert memory.devices["fan"] == %{by: {2, "a"}, set: %{"fan_speed" => 0.8}, done: false}
      assert memory.devices["curtain"] == %{by: {3, "a"}, set: %{"position" => 0}, done: true}
    end

    test "the first otherwise is the one that counts" do
      rules = [{1, rule([{"a", @humid, 0.8}], 0.3)}, {2, rule([{"a", @humid, 0.8}], 0.2)}]
      memory = decide(Engine.new(), rules, 0, %{@humidity => 0.5})
      assert memory.devices["fan"].by == {1, :otherwise}
    end

    test "never mixes what two lines set for one device" do
      lamp = &%{"lamp" => &1}
      film = line("a", {:is, @smoke, true}, lamp.(%{"on" => false}))
      evening = line("b", @night, lamp.(%{"on" => true, "level" => 0.5}))
      rule = %Rule{lines: [film, evening], otherwise: %{}}

      assert Engine.new() |> decide(rule, 0, %{@smoke => true}) |> wanted() ==
               lamp.(%{"on" => false})
    end

    test "sets the device again when another line wants the same of it" do
      # Someone may have changed it by hand under the line before.
      rule = rule([{"a", {:is, @smoke, true}, 0.8}, {"b", @humid, 0.8}])
      wet = %{@smoke => false, @humidity => 0.8}
      memory = Engine.new() |> decide(rule, 0, wet) |> Engine.done("fan")

      memory = decide(memory, rule, 1, %{wet | @smoke => true})
      assert memory.devices["fan"] == %{by: {1, "a"}, set: %{"fan_speed" => 0.8}, done: false}
    end

    test "a rule that goes leaves its devices to the others, and comes back afresh" do
      values = %{@smoke => true, @humidity => 0.8}
      memory = decide(Engine.new(), house(), 0, values)
      memory = memory |> Engine.done("fan") |> Engine.done("curtain")
      [smoke, fan, night] = house()

      memory = decide(memory, [fan, night], 1, values)
      assert wanted(memory) == both(0.8, 0)

      # No rule names the curtain any more, and nothing is kept of it.
      memory = decide(memory, [fan], 2, values)
      assert Map.keys(memory.devices) == ["fan"]
      assert Map.keys(memory.lines) == [{2, "a"}]

      memory = decide(memory, [smoke, fan], 3, values)
      assert wanted(memory) == both(0, 1)
      refute memory.devices["curtain"].done
    end

    test "another order counts at once, and changes nothing where the same line wins" do
      [smoke, fan, night] = house()
      values = %{@smoke => false, @humidity => 0.8}
      memory = decide(Engine.new(), [smoke, fan, night], 0, values)
      memory = memory |> Engine.done("fan") |> Engine.done("curtain")

      memory = decide(memory, [night, smoke, fan], 0, values)
      assert %{by: {3, "a"}, done: false} = memory.devices["fan"]
      assert %{by: {3, "a"}, done: true} = memory.devices["curtain"]
    end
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

    # The clock is set back an hour.
    assert winners(rule, [{120, wet}, {60, wet}, {74, wet}, {75, wet}]) ==
             [:otherwise, :otherwise, :otherwise, "a"]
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

  describe "an alarm that is gone" do
    test "stays on until it reports that it is off, also after a restart" do
      steps = [
        {0, %{@smoke => true}},
        {1, %{}},
        {60, %{}},
        :restart,
        {5000, %{}},
        {5060, %{}},
        {5061, %{@smoke => false}},
        {5062, %{}}
      ]

      assert winners(rule([{"a", {:is, @smoke, true}, 0}]), steps) ==
               ["a", "a", "a", :restart, "a", "a", :otherwise, :otherwise]
    end

    test "counts for every condition that reads it" do
      quiet = {:is, @smoke, false}
      long = {:lasts, 30, {:is, @smoke, true}}
      steps = [{0, %{@smoke => true}}, {1, %{}}, {29, %{}}, {30, %{}}]

      assert winners(rule([{"a", long, 0}]), steps) == [:otherwise, :otherwise, :otherwise, "a"]
      assert winners(rule([{"a", quiet, 0.8}]), steps) == List.duplicate(:otherwise, 4)
    end

    test "does not hold the other values of its line" do
      both = {:all, [{:is, @smoke, true}, @humid]}
      steps = [{0, %{@smoke => true, @humidity => 0.8}}, {1, %{}}, {10, %{}}, {11, %{}}]
      assert winners(rule([{"a", both, 0}]), steps) == ["a", "a", "a", :otherwise]
    end

    test "that was off is unknown, like any other value" do
      quiet = rule([{"a", {:is, @smoke, false}, 0.8}])
      steps = [{0, %{@smoke => false}}, {1, %{}}, {10, %{}}, {11, %{}}]
      assert winners(quiet, steps) == ["a", "a", "a", :otherwise]
    end

    test "is forgotten when no rule that is on reads it" do
      smoke = rule([{"a", {:is, @smoke, true}, 0}])
      memory = decide(Engine.new(), smoke, 0, %{@smoke => true})
      memory = decide(memory, smoke, 30, %{})
      assert by(memory, "fan") == "a"

      memory = decide(memory, [], 31, %{})
      assert winners(smoke, [{32, %{}}], memory) == [:otherwise]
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
      rule = rule([{"a", @humid, 0.8}])
      memory = Engine.new() |> decide(rule, 0, wet) |> Engine.done("fan")

      memory = decide(memory, rule([{"a", @humid, 0.6}]), 1, wet)
      assert memory.devices["fan"] == %{by: {1, "a"}, set: %{"fan_speed" => 0.6}, done: false}
    end

    test "starts over with a line whose condition changed" do
      memory = decide(Engine.new(), rule([{"a", @humid, 0.8}]), 0, %{@humidity => 0.8})
      changed = rule([{"a", {:above, @humidity, 0.75, 0.1}, 0.8}])
      assert winners(changed, [{1, %{@humidity => 0.7}}], memory) == [:otherwise]
    end
  end

  # Whole days with everything that goes wrong in a house. The same --seed
  # gives the same days.
  test "ends on the right lines and never undoes a setting by hand" do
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
  @devices ~w(fan curtain lamp)

  defp day_rules do
    lamp = &%{"lamp" => %{"on" => &1}}
    humid = {:any, [@humid, {:lasts, 15, {:above, @damp, 0.6, 0.1}}]}

    [
      {1,
       %Rule{
         lines: [
           line("smoke", {:is, @smoke, true}, Map.merge(both(0.0, 1.0), lamp.(true)))
         ],
         otherwise: %{}
       }},
      {2,
       %Rule{
         lines: [
           line("humid", humid, fan(0.8)),
           line("warm", {:all, [{:above, @warm, 25, 1}, {:is, @open, false}]}, both(0.5, 0.4))
         ],
         otherwise: Map.merge(fan(0.2), lamp.(false))
       }},
      {3, %Rule{lines: [line("open", {:is, @open, true}, both(0.1, 0.0))], otherwise: %{}}}
    ]
  end

  # What should come out, from the conditions as they are, written without
  # the engine. nil when nothing decides.
  defp right(values) do
    smoke = values[@smoke]
    humid = values[@humidity] > 0.7 or values[@damp] > 0.6
    warm = values[@warm] > 25 and not values[@open]

    %{
      "fan" =>
        cond do
          smoke -> {{1, "smoke"}, %{"fan_speed" => 0.0}}
          humid -> {{2, "humid"}, %{"fan_speed" => 0.8}}
          warm -> {{2, "warm"}, %{"fan_speed" => 0.5}}
          values[@open] -> {{3, "open"}, %{"fan_speed" => 0.1}}
          true -> {{2, :otherwise}, %{"fan_speed" => 0.2}}
        end,
      "curtain" =>
        cond do
          smoke -> {{1, "smoke"}, %{"position" => 1.0}}
          warm -> {{2, "warm"}, %{"position" => 0.4}}
          values[@open] -> {{3, "open"}, %{"position" => 0.0}}
          true -> {nil, nil}
        end,
      "lamp" =>
        if(smoke,
          do: {{1, "smoke"}, %{"on" => true}},
          else: {{2, :otherwise}, %{"on" => false}}
        )
    }
  end

  defp day(seed) do
    :rand.seed(:exsss, seed)

    values = %{@smoke => false, @humidity => 0.55, @damp => 0.45, @warm => 22.0, @open => false}
    # What it has, which line the house saw decide apart from what the engine
    # remembers, and until which minute it is gone.
    device = %{has: nil, by: nil, by_hand: false, unreachable: 0}

    house = %{
      values: values,
      memory: Engine.new(),
      devices: Map.new(@devices, &{&1, device}),
      # Until which minute Huismus and the sensors are gone.
      off: 0,
      lost: 0,
      # What the smoke alarm reported last.
      smoke: false,
      faults: []
    }

    house = Enum.reduce(1..1440, house, &minute(&1, random(&2, &1)))

    # Then all is reachable and no value is between its thresholds.
    values = %{
      @smoke => chance(0.2),
      @humidity => Enum.random([0.4, 0.8]),
      @damp => Enum.random([0.4, 0.7]),
      @warm => Enum.random([20, 27]),
      @open => chance(0.5)
    }

    devices = Map.new(house.devices, fn {id, device} -> {id, %{device | unreachable: 0}} end)
    house = %{house | values: values, off: min(house.off, 1441), lost: 0, devices: devices}
    house = Enum.reduce(1441..1480, house, &minute/2)

    for {id, {by, set}} <- right(values), device = house.devices[id], reduce: house.faults do
      faults ->
        cond do
          device.by != by ->
            [{:wrong_line, seed, id, device.by, by} | faults]

          set != nil and not device.by_hand and device.has != set ->
            [{:not_set, seed, id} | faults]

          true ->
            faults
        end
    end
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

    house =
      if now >= house.off and chance(0.004),
        do: %{house | off: now + Enum.random(2..60)},
        else: house

    devices = Map.new(house.devices, fn {id, device} -> {id, random(device, id, house, now)} end)
    %{house | devices: devices}
  end

  defp random(device, id, house, now) do
    device =
      if chance(0.01), do: %{device | unreachable: now + Enum.random(1..40)}, else: device

    # By hand counts from when the rules were done with it.
    if now >= device.unreachable and chance(0.01),
      do: %{device | has: :by_hand, by_hand: match?(%{done: true}, house.memory.devices[id])},
      else: device
  end

  defp minute(now, %{off: off} = house) when now < off, do: house

  defp minute(now, house) do
    # The sensors report again a little after the start.
    house =
      if now == house.off,
        do: %{house | memory: Engine.restarted(house.memory), lost: max(house.lost, now + 2)},
        else: house

    values = if now < house.lost, do: %{}, else: house.values
    house = %{house | memory: decide(house.memory, day_rules(), now, values)}
    house = %{house | smoke: Map.get(values, @smoke, house.smoke)}

    house =
      if house.smoke == (house.memory.devices["fan"].by == {1, "smoke"}),
        do: house,
        else: %{house | faults: [{:smoke, now} | house.faults]}

    Enum.reduce(@devices, house, &deliver(&1, &2, now))
  end

  defp deliver(id, house, now) do
    device = house.devices[id]
    wanted = house.memory.devices[id]
    device = %{device | by_hand: device.by_hand and wanted.by == device.by, by: wanted.by}

    if wanted.done or now < device.unreachable do
      put_in(house.devices[id], device)
    else
      faults = if device.by_hand, do: [{:undid_hand, id, now} | house.faults], else: house.faults
      device = %{device | has: wanted.set}
      memory = Engine.done(house.memory, id)
      %{house | devices: %{house.devices | id => device}, memory: memory, faults: faults}
    end
  end

  defp chance(p), do: :rand.uniform() < p

  defp walk(value, step, low, high),
    do: (value + (:rand.uniform() - 0.5) * step) |> max(low) |> min(high)

  test "explains each condition, and since when it counts" do
    lasts = {:lasts, 5, {:is, @smoke, false}}
    rule = rule([{"a", {:all, [@humid, lasts, {:is, {"gone", "smoke"}, true}]}, 1}])
    values = &%{@humidity => &1, @smoke => false}
    world = &%{values: values.(&2), alarms: [], at: &1, time: ~T[00:00:00]}

    memory = Engine.decide([{1, rule}], Engine.new(), world.(@midnight, 0.75))
    # Below the threshold, but within its margin.
    later = world.(DateTime.add(@midnight, 3, :minute), 0.65)
    memory = Engine.decide([{1, rule}], memory, later)

    assert Engine.explain(1, hd(rule.lines), memory, later) == [
             %{if: @humid, holds: true, since: nil},
             %{if: lasts, holds: false, since: @midnight},
             %{if: {:is, {"gone", "smoke"}, true}, holds: :unknown, since: nil}
           ]
  end

  test "evaluates sun bounds and days of week conditions" do
    # 2026-12-22 is a Tuesday.
    make_world = fn time, sun ->
      %{values: %{}, alarms: [], at: @midnight, time: time, date: ~D[2026-12-22], sun: sun}
    end

    sun_rule =
      rule([{"a", {:between, {:sun, :sunset, -30}, {:sun, :sunrise, 15}}, 0.8}], 0.2)

    sun = %{sunrise: ~T[08:45:00], sunset: ~T[16:30:00]}

    assert Engine.decide([{1, sun_rule}], Engine.new(), make_world.(~T[16:00:00], sun)).devices[
             "fan"
           ].by == {1, "a"}

    assert Engine.decide([{1, sun_rule}], Engine.new(), make_world.(~T[12:00:00], sun)).devices[
             "fan"
           ].by == {1, :otherwise}

    assert Engine.decide([{1, sun_rule}], Engine.new(), make_world.(~T[08:59:00], sun)).devices[
             "fan"
           ].by == {1, "a"}

    assert Engine.decide([{1, sun_rule}], Engine.new(), make_world.(~T[09:00:00], sun)).devices[
             "fan"
           ].by == {1, :otherwise}

    # Missing sun (polar day/night or unconfigured) is :unknown.
    polar = make_world.(~T[12:00:00], %{sunrise: nil, sunset: nil})
    memory = Engine.decide([{1, sun_rule}], Engine.new(), polar)
    assert [%{holds: :unknown}] = Engine.explain(1, hd(sun_rule.lines), memory, polar)

    # Days condition: 2026-12-22 is Tuesday.
    tue_rule = rule([{"a", {:days, ["mon", "tue"]}, 0.8}], 0.2)
    weekend_rule = rule([{"a", {:days, ["sat", "sun"]}, 0.8}], 0.2)

    assert Engine.decide([{1, tue_rule}], Engine.new(), make_world.(~T[12:00:00], nil)).devices[
             "fan"
           ].by == {1, "a"}

    assert Engine.decide([{1, weekend_rule}], Engine.new(), make_world.(~T[12:00:00], nil)).devices[
             "fan"
           ].by == {1, :otherwise}
  end
end
