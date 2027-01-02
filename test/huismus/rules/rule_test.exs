defmodule Huismus.Rules.RuleTest do
  use ExUnit.Case, async: true

  alias Huismus.Rules.Rule

  @humid %{"above" => %{"of" => ["bath", "humidity"], "than" => 0.7, "margin" => 0.1}}

  defp fan(speed), do: %{"itho" => %{"fan_speed" => speed}}

  defp rule(condition, changes \\ %{}) do
    Map.merge(
      %{
        "version" => 1,
        "kind" => "while",
        "lines" => [%{"id" => "a", "if" => condition, "set" => fan(0.8)}],
        "otherwise" => fan(0.2)
      },
      changes
    )
  end

  test "reads every condition" do
    json = """
    {"version": 1, "kind": "while",
     "lines": [{"id": "a", "if": {"any": [
       {"above": {"of": ["bath", "humidity"],
                  "than": {"of": ["living", "humidity"], "plus": 0.15}, "margin": 0.05}},
       {"all": [
         {"lasts": {"minutes": 15, "if":
           {"below": {"of": ["bath", "temperature"], "than": 18, "margin": 1}}}},
         {"is": {"of": ["window", "open"], "value": false}},
         {"between": {"from": "23:00", "to": "07:00"}}]}]},
       "set": {"itho": {"fan_speed": 0.8}, "lamp": {"on": true, "level": 0.5}}}]}
    """

    assert {:ok, %Rule{otherwise: otherwise, lines: [line]} = rule} =
             json |> JSON.decode!() |> Rule.parse()

    assert otherwise == %{}
    assert Rule.devices(rule) == ["itho", "lamp"]

    assert line == %{
             id: "a",
             set: %{"itho" => %{"fan_speed" => 0.8}, "lamp" => %{"on" => true, "level" => 0.5}},
             if:
               {:any,
                [
                  {:above, {"bath", "humidity"}, {{"living", "humidity"}, 0.15}, 0.05},
                  {:all,
                   [
                     {:lasts, 15, {:below, {"bath", "temperature"}, 18, 1}},
                     {:is, {"window", "open"}, false},
                     {:between, ~T[23:00:00], ~T[07:00:00]}
                   ]}
                ]}
           }
  end

  test "refuses a rule with a part it does not know, wherever it is" do
    later = %{"after" => %{"event" => %{}, "minutes" => 30}}

    assert Rule.parse(rule(later)) == {:error, {:unknown, "after"}}
    assert Rule.parse(rule(%{"any" => [@humid, later]})) == {:error, {:unknown, "after"}}

    assert Rule.parse(rule(%{"lasts" => %{"minutes" => 5, "if" => later}})) ==
             {:error, {:unknown, "after"}}

    assert Rule.parse(rule(@humid, %{"until" => "morning"})) == {:error, {:unknown, "until"}}
    assert Rule.parse(rule(@humid, %{"version" => 2})) == {:error, {:unknown, {"while", 2}}}

    assert Rule.parse(rule(@humid, %{"kind" => "schedule"})) ==
             {:error, {:unknown, {"schedule", 1}}}
  end

  test "refuses conditions that are not complete" do
    for {name, arg} <- [
          {"above", %{"of" => ["bath", "humidity"], "than" => 0.7}},
          {"above", %{"of" => ["bath", "humidity"], "than" => 0.7, "margin" => -0.1}},
          {"is", %{"of" => ["window", "open"], "value" => nil}},
          {"between", %{"from" => "07:00", "to" => "07:00"}},
          {"between", %{"from" => "7 am", "to" => "23:00"}},
          {"lasts", %{"minutes" => 0, "if" => @humid}},
          {"all", []},
          {"any", []}
        ],
        do: assert(Rule.parse(rule(%{name => arg})) == {:error, {:invalid, name}})
  end

  test "refuses lines that set nothing, and those that share an id" do
    for set <- [nil, 0.8, %{}, %{"itho" => %{}}, %{"itho" => 0.8}, fan(nil), fan([1])] do
      line = %{"id" => "a", "if" => @humid, "set" => set}
      assert Rule.parse(rule(@humid, %{"lines" => [line]})) == {:error, {:invalid, "set"}}
      assert Rule.parse(rule(@humid, %{"otherwise" => set})) == {:error, {:invalid, "otherwise"}}
    end

    line = %{"id" => "a", "if" => @humid, "set" => fan(1)}
    assert Rule.parse(rule(@humid, %{"lines" => [line, line]})) == {:error, {:invalid, "id"}}
    assert Rule.parse(rule(@humid, %{"lines" => []})) == {:error, {:invalid, "lines"}}
    assert Rule.parse(rule(@humid, %{"lines" => nil})) == {:error, {:invalid, "lines"}}
  end

  test "parses and round-trips sun bounds and days conditions" do
    sun_cond = %{
      "between" => %{
        "from" => %{"sun" => "sunset", "offset" => -30},
        "to" => %{"sun" => "sunrise", "offset" => 15}
      }
    }

    assert {:ok, %Rule{lines: [%{if: parsed_sun}]}} = Rule.parse(rule(sun_cond))
    assert parsed_sun == {:between, {:sun, :sunset, -30}, {:sun, :sunrise, 15}}
    assert Rule.condition_to_json(parsed_sun) == sun_cond

    # Canonicalizes weekday order.
    days_cond = %{"days" => ["fri", "mon", "wed"]}
    assert {:ok, %Rule{lines: [%{if: parsed_days}]}} = Rule.parse(rule(days_cond))
    assert parsed_days == {:days, ["mon", "wed", "fri"]}
    assert Rule.reads(parsed_days) == []
    assert Rule.condition_to_json(parsed_days) == %{"days" => ["mon", "wed", "fri"]}

    # Rejects invalid sun bounds and days.
    assert Rule.parse(rule(%{"between" => %{"from" => %{"sun" => "noon"}, "to" => "07:00"}})) ==
             {:error, {:invalid, "between"}}

    assert Rule.parse(
             rule(%{
               "between" => %{"from" => %{"sun" => "sunrise", "offset" => 800}, "to" => "07:00"}
             })
           ) ==
             {:error, {:invalid, "between"}}

    assert Rule.parse(rule(%{"days" => []})) == {:error, {:invalid, "days"}}
    assert Rule.parse(rule(%{"days" => ["mon", "mon"]})) == {:error, {:invalid, "days"}}
    assert Rule.parse(rule(%{"days" => ["funday"]})) == {:error, {:invalid, "days"}}
  end
end
