defmodule Huismus.Rules.RuleTest do
  use ExUnit.Case, async: true

  alias Huismus.Rules.Rule

  @humid %{"above" => %{"of" => ["bath", "humidity"], "than" => 0.7, "margin" => 0.1}}

  defp rule(condition, changes \\ %{}) do
    Map.merge(
      %{
        "version" => 1,
        "kind" => "while",
        "target" => %{"device" => "itho", "keys" => ["fan_speed"]},
        "lines" => [%{"id" => "a", "if" => condition, "set" => %{"fan_speed" => 0.8}}],
        "otherwise" => %{"fan_speed" => 0.2}
      },
      changes
    )
  end

  test "reads every condition" do
    json = """
    {"version": 1, "kind": "while",
     "target": {"device": "itho", "keys": ["fan_speed"]},
     "lines": [{"id": "a", "set": {"fan_speed": 0.8}, "if": {"any": [
       {"above": {"of": ["bath", "humidity"],
                  "than": {"of": ["living", "humidity"], "plus": 0.15}, "margin": 0.05}},
       {"all": [
         {"lasts": {"minutes": 15, "if":
           {"below": {"of": ["bath", "temperature"], "than": 18, "margin": 1}}}},
         {"is": {"of": ["window", "open"], "value": false}},
         {"between": {"from": "23:00", "to": "07:00"}}]}]}}]}
    """

    assert {:ok, %Rule{device: "itho", keys: ["fan_speed"], otherwise: nil, lines: [line]}} =
             json |> JSON.decode!() |> Rule.parse()

    assert line == %{
             id: "a",
             set: %{"fan_speed" => 0.8},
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
    assert Rule.parse(rule(@humid, %{"kind" => "when"})) == {:error, {:unknown, {"when", 1}}}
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

  test "refuses lines that do not set the whole target, or share an id" do
    lamp = %{"target" => %{"device" => "lamp", "keys" => ["on", "level"]}}
    assert Rule.parse(rule(@humid, lamp)) == {:error, {:invalid, "set"}}

    line = %{"id" => "a", "if" => @humid, "set" => %{"fan_speed" => 1}}
    assert Rule.parse(rule(@humid, %{"lines" => [line, line]})) == {:error, {:invalid, "id"}}
  end

  test "refuses a condition on what the rule itself sets" do
    own = %{"of" => ["itho", "fan_speed"], "than" => 0.5, "margin" => 0}
    assert Rule.parse(rule(%{"above" => own})) == {:error, :reads_its_target}

    # Another value of the same device is fine.
    assert {:ok, _} = Rule.parse(rule(%{"above" => %{own | "of" => ["itho", "humidity"]}}))
  end
end
