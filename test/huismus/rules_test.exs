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

  defp rule(device, key, value, condition) do
    %{
      "version" => 1,
      "kind" => "while",
      "target" => %{"device" => device, "keys" => [key]},
      "lines" => [%{"id" => "a", "if" => condition, "set" => %{key => value}}]
    }
  end

  test "saves, changes, turns off and deletes a rule", %{fan: fan} do
    Rules.subscribe()
    json = rule(fan, "fan_speed", 0.8, above([fan, "humidity"], 0.7))

    assert {:ok, saved} = Rules.create(json)
    assert_receive :rules_changed
    assert [%{rule: ^json, enabled: true}] = Rules.list()

    json = put_in(json, ["otherwise"], %{"fan_speed" => 0.2})
    assert {:ok, saved} = Rules.update(saved, json)
    assert {:ok, saved} = Rules.enable(saved, false)
    assert [%{rule: ^json, enabled: false}] = Rules.list()

    assert {:ok, _} = Rules.delete(saved)
    # Such as from a second page.
    assert {:ok, _} = Rules.delete(saved)
    assert Rules.list() == []
  end

  test "refuses what a device cannot take or does not have", %{fan: fan, curtain: curtain} do
    humid = above([fan, "humidity"], 0.7)

    for {json, reason} <- [
          {rule(curtain, "position", 1, humid), :out_of_range},
          {rule(curtain, "position", "open", humid), :invalid_value},
          {rule(curtain, "temperature", 20, humid), :not_settable},
          {rule(curtain, "colour", 1, humid), {:unknown_capability, {curtain, "colour"}}},
          {rule(curtain, "position", 0, above(["gone", "humidity"], 0.7)),
           {:unknown_capability, {"gone", "humidity"}}},
          {rule(curtain, "position", 0, above([fan, "smoke"], 0.7)), :not_a_number},
          {rule(curtain, "position", 0, above([fan, "humidity"], 0.7, 0)), :no_margin},
          {rule(curtain, "position", 0, %{"is" => %{"of" => [fan, "smoke"], "value" => "yes"}}),
           :invalid_value},
          {rule(
             curtain,
             "position",
             0,
             above([fan, "humidity"], %{"of" => [curtain, "temperature"], "plus" => 0})
           ), :other_unit},
          {rule(curtain, "position", 0, %{"after" => %{}}), {:unknown, "after"}}
        ],
        do: assert(Rules.create(json) == {:error, reason})

    assert Rules.list() == []
  end

  test "refuses a second rule for the same setting", %{fan: fan, curtain: curtain} do
    humid = above([fan, "humidity"], 0.7)
    assert {:ok, saved} = Rules.create(rule(fan, "fan_speed", 0.8, humid))
    assert Rules.create(rule(fan, "fan_speed", 0.5, humid)) == {:error, :target_taken}
    assert {:ok, _} = Rules.create(rule(curtain, "position", 0, humid))

    # Changing a rule does not count itself.
    assert {:ok, _} = Rules.update(saved, rule(fan, "fan_speed", 0.6, humid))
  end

  test "refuses rules that react to each other in a circle", %{fan: fan, curtain: curtain} do
    assert {:ok, _} = Rules.create(rule(fan, "fan_speed", 0.8, above([curtain, "position"], 0.5)))

    assert Rules.create(rule(curtain, "position", 0, above([fan, "fan_speed"], 0.5))) ==
             {:error, :circle}
  end

  test "keeps a rule of a later version, and saves others next to it", %{fan: fan} do
    later = %{"version" => 2, "kind" => "when", "anything" => [1]}
    Repo.insert!(%Rules.SavedRule{rule: later})

    assert {:ok, _} =
             Rules.create(rule(fan, "fan_speed", 0.8, above([fan, "humidity"], 0.7)))

    assert [%{rule: ^later}, _] = Rules.list()
  end
end
