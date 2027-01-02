defmodule Huismus.RulesTest do
  # Huismus.Home is one process for the whole app.
  use Huismus.DataCase, async: false

  alias Huismus.{Home, Rules}

  @entry "rules-test"

  setup do
    on_exit(fn -> Home.remove_entry(@entry) end)

    Home.announce(@entry, %{
      uid: "fan",
      name: "Fan",
      capabilities: [
        %{key: "fan_speed", kind: "fan_speed"},
        %{key: "humidity", kind: "humidity"},
        %{key: "smoke", kind: "smoke"}
      ]
    })

    Home.announce(@entry, %{
      uid: "curtain",
      name: "Curtain",
      capabilities: [
        %{key: "position", kind: "position", max: 0.9},
        %{key: "temperature", kind: "temperature"}
      ]
    })

    %{fan: id("Fan"), curtain: id("Curtain")}
  end

  defp id(name), do: Enum.find(Home.devices(), &(&1.entry == @entry and &1.name == name)).id

  defp above(of, than, margin \\ 0.1),
    do: %{"above" => %{"of" => of, "than" => than, "margin" => margin}}

  defp rule(device, key, value, condition),
    do: rule([line("a", condition, %{device => %{key => value}})])

  defp rule(lines), do: %{"version" => 1, "kind" => "while", "lines" => lines}
  defp line(id, condition, set), do: %{"id" => id, "if" => condition, "set" => set}

  test "saves, changes, turns off and deletes a rule", %{fan: fan} do
    Rules.subscribe()
    json = rule(fan, "fan_speed", 0.8, above([fan, "humidity"], 0.7))

    assert {:ok, saved} = Rules.save(json)
    assert_receive :rules_changed
    assert [%{rule: ^json, enabled: true}] = Rules.list()

    json = put_in(json, ["otherwise"], %{fan => %{"fan_speed" => 0.2}})
    assert {:ok, saved} = Rules.save(saved, json)
    assert {:ok, saved} = Rules.enable(saved, false)
    assert [%{rule: ^json, enabled: false}] = Rules.list()

    assert {:ok, _} = Rules.delete(saved)
    # Such as from a second page.
    assert {:ok, _} = Rules.delete(saved)
    assert Rules.list() == []
  end

  test "refuses what a device cannot take or does not have, with error paths", %{
    fan: fan,
    curtain: curtain
  } do
    humid = above([fan, "humidity"], 0.7)

    for {json, expected} <- [
          {rule(curtain, "position", 1, humid),
           [{[:line, "a", :set, {curtain, "position"}], :out_of_range}]},
          {rule(curtain, "position", "open", humid),
           [{[:line, "a", :set, {curtain, "position"}], :invalid_value}]},
          {rule(curtain, "temperature", 20, humid),
           [{[:line, "a", :set, {curtain, "temperature"}], :not_settable}]},
          {rule(curtain, "colour", 1, humid),
           [{[:line, "a", :set, {curtain, "colour"}], {:unknown_capability, {curtain, "colour"}}}]},
          {rule(curtain, "position", 0, above(["gone", "humidity"], 0.7)),
           [{[:line, "a", :if], {:unknown_capability, {"gone", "humidity"}}}]},
          {rule(curtain, "position", 0, above([fan, "smoke"], 0.7)),
           [{[:line, "a", :if], :not_a_number}]},
          {rule(curtain, "position", 0, above([fan, "humidity"], 0.7, 0)),
           [{[:line, "a", :if], :no_margin}]},
          {rule(curtain, "position", 0, %{"is" => %{"of" => [fan, "smoke"], "value" => "yes"}}),
           [{[:line, "a", :if], :invalid_value}]},
          {rule(
             curtain,
             "position",
             0,
             above([fan, "humidity"], %{"of" => [curtain, "temperature"], "plus" => 0})
           ), [{[:line, "a", :if], :other_unit}]},
          {rule(curtain, "position", 0, %{"after" => %{}}), [{[:rule], {:unknown, "after"}}]}
        ],
        do: assert(Rules.save(json) == {:error, expected})

    assert Rules.list() == []
  end

  test "checks every device of a line, and the otherwise", %{fan: fan, curtain: curtain} do
    humid = above([fan, "humidity"], 0.7)
    set = &%{fan => %{"fan_speed" => &1}, curtain => %{"position" => &2}}

    assert Rules.save(rule([line("a", humid, set.(0.8, 1))])) ==
             {:error, [{[:line, "a", :set, {curtain, "position"}], :out_of_range}]}

    json = rule([line("a", humid, set.(0.8, 0.9))])

    assert Rules.save(Map.put(json, "otherwise", %{fan => %{"fan_speed" => 2}})) ==
             {:error, [{[:otherwise, {fan, "fan_speed"}], :out_of_range}]}

    assert {:ok, _} = Rules.save(json)
  end

  test "keeps the rules in order, and moves one up", %{fan: fan} do
    humid = above([fan, "humidity"], 0.7)
    create = fn speed -> Rules.save(rule(fan, "fan_speed", speed, humid)) end
    # All three set the same device; the order decides.
    [{:ok, a}, {:ok, b}, {:ok, c}] = Enum.map([0.1, 0.2, 0.3], create)
    ids = fn -> Enum.map(Rules.list(), & &1.id) end
    assert ids.() == [a.id, b.id, c.id]

    Rules.move_up(c)
    assert ids.() == [a.id, c.id, b.id]
    Rules.move_up(c)
    Rules.move_up(c)
    assert ids.() == [c.id, a.id, b.id]

    Rules.delete(b)
    Rules.move_up(b)
    {:ok, d} = create.(0.4)
    assert ids.() == [c.id, a.id, d.id]

    {:ok, _} = Rules.enable(c, false)
    assert [{id, _}, _] = Rules.running(Rules.list())
    assert id == a.id
  end

  describe "settings that lead back to themselves" do
    defp fan_on(of, id, fan),
      do: line(id, above(of, 0.5), %{fan => %{"fan_speed" => 0.8}})

    defp close_on(of, id, curtain),
      do: line(id, above(of, 0.5), %{curtain => %{"position" => 0}})

    test "are refused, in one line, one rule or two", %{fan: fan, curtain: curtain} do
      speed = [fan, "fan_speed"]
      position = [curtain, "position"]

      assert Rules.save(rule([fan_on(speed, "a", fan)])) ==
               {:error, [{[:line, "a"], :circle}]}

      both = rule([fan_on(position, "a", fan), close_on(speed, "b", curtain)])

      assert Rules.save(both) ==
               {:error, [{[:line, "a"], :circle}, {[:line, "b"], :circle}]}

      assert {:ok, saved} = Rules.save(rule([fan_on(position, "a", fan)]))

      assert Rules.save(rule([close_on(speed, "a", curtain)])) ==
               {:error, [{[:line, "a"], :circle}]}

      # Changing a rule does not count what it was.
      assert {:ok, _} = Rules.save(saved, rule([close_on(speed, "a", curtain)]))
    end

    test "are not those of a device that another line reads", %{fan: fan, curtain: curtain} do
      humid = above([fan, "humidity"], 0.7)
      close = line("b", humid, %{curtain => %{"position" => 0}})
      assert {:ok, _} = Rules.save(rule([fan_on([curtain, "position"], "a", fan), close]))
    end
  end

  test "keeps a rule of a later version, and saves others next to it", %{fan: fan} do
    later = %{"version" => 2, "kind" => "when", "anything" => [1]}
    Repo.insert!(%Rules.SavedRule{rule: later, position: 1})

    assert {:ok, _} =
             Rules.save(rule(fan, "fan_speed", 0.8, above([fan, "humidity"], 0.7)))

    assert [%{rule: ^later}, _] = Rules.list()
  end

  test "refuses event capabilities in rules and accepts new state/control kinds" do
    Home.announce(@entry, %{
      uid: "multi",
      name: "Multi",
      capabilities: [
        %{key: "button", kind: "button"},
        %{key: "water_leak", kind: "water_leak"},
        %{key: "on", kind: "on"},
        %{key: "thermostat_mode", kind: "thermostat_mode"},
        %{key: "target_temperature", kind: "target_temperature"}
      ]
    })

    multi = id("Multi")

    assert Rules.save(
             rule(multi, "on", true, %{"is" => %{"of" => [multi, "button"], "value" => "press"}})
           ) == {:error, [{[:line, "a", :if], :not_a_state}]}

    leak = %{"is" => %{"of" => [multi, "water_leak"], "value" => true}}
    assert {:ok, _} = Rules.save(rule(multi, "on", false, leak))
    assert {:ok, _} = Rules.save(rule(multi, "thermostat_mode", "off", leak))
    assert {:ok, _} = Rules.save(rule(multi, "target_temperature", 18.0, leak))
  end

  test "requires configured location for sun bounds", %{fan: fan} do
    previous = Application.get_env(:huismus, :location)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:huismus, :location, previous),
        else: Application.delete_env(:huismus, :location)
    end)

    Application.delete_env(:huismus, :location)

    sun_rule =
      rule(fan, "fan_speed", 0.5, %{
        "between" => %{"from" => %{"sun" => "sunset", "offset" => 0}, "to" => "23:00"}
      })

    assert Rules.save(sun_rule) == {:error, [{[:line, "a", :if], :no_location}]}

    Application.put_env(:huismus, :location, {52.3676, 4.9041})
    assert {:ok, _} = Rules.save(sun_rule)
  end

  test "parses and checks event-triggered when rules and toggle actions", %{fan: fan} do
    Home.announce(@entry, %{
      uid: "btn-lamp",
      name: "BtnLamp",
      capabilities: [
        %{key: "button", kind: "button"},
        %{key: "on", kind: "on"},
        %{key: "humidity", kind: "humidity"}
      ]
    })

    dev = id("BtnLamp")

    valid_when = %{
      "version" => 1,
      "kind" => "when",
      "on" => %{"of" => [dev, "button"], "event" => "press"},
      "if" => %{"between" => %{"from" => "18:00", "to" => "23:00"}},
      "do" => %{dev => %{"on" => %{"toggle" => true}}, fan => %{"fan_speed" => 0.5}}
    }

    assert {:ok, parsed} = Rules.Rule.parse(valid_when)
    assert parsed.kind == :when
    assert parsed.on == {{dev, "button"}, "press"}
    assert parsed.do == %{dev => %{"on" => :toggle}, fan => %{"fan_speed" => 0.5}}
    assert Rules.Rule.devices(parsed) == Enum.sort([dev, fan])
    assert Rules.Rule.trigger_device(parsed) == dev
    assert {:ok, _} = Rules.save(valid_when)

    # Toggle is rejected in while rules.
    assert {:error, [{[:rule], {:invalid, "set"}}]} =
             Rules.save(
               rule(dev, "on", %{"toggle" => true}, %{
                 "between" => %{"from" => "08:00", "to" => "10:00"}
               })
             )

    # Non-event trigger rejected.
    bad_trigger = Map.put(valid_when, "on", %{"of" => [dev, "humidity"], "event" => "press"})
    assert {:error, [{[:on], :not_an_event}]} = Rules.save(bad_trigger)

    # Toggle on non-boolean rejected.
    bad_toggle = Map.put(valid_when, "do", %{fan => %{"fan_speed" => %{"toggle" => true}}})
    assert {:error, [{[:do, {^fan, "fan_speed"}], :not_toggleable}]} = Rules.save(bad_toggle)

    # Duration guard (`lasts`) rejected in when rules.
    lasts_guard =
      Map.put(valid_when, "if", %{
        "lasts" => %{"minutes" => 5, "if" => %{"is" => %{"of" => [dev, "on"], "value" => true}}}
      })

    assert {:error, [{[:if], :not_in_when}]} = Rules.save(lasts_guard)
  end
end
