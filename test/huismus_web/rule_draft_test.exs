defmodule HuismusWeb.RuleDraftTest do
  use ExUnit.Case, async: true

  alias Huismus.Home.Kind
  alias Huismus.Rules.Rule
  alias HuismusWeb.RuleDraft

  @capabilities Map.new(
                  [
                    {{"fan", "fan_speed"}, "fan_speed"},
                    {{"bath", "humidity"}, "humidity"},
                    {{"living", "humidity"}, "humidity"},
                    {{"living", "temperature"}, "temperature"},
                    {{"hall", "smoke"}, "smoke"}
                  ],
                  fn {of, kind} -> {of, %{kind: Kind.of(%{kind: kind})}} end
                )

  defp json(lines, otherwise \\ %{}) do
    Map.merge(otherwise, %{
      "version" => 1,
      "kind" => "while",
      "target" => %{"device" => "fan", "keys" => ["fan_speed"]},
      "lines" => lines
    })
  end

  defp line(id, condition, speed),
    do: %{"id" => id, "if" => condition, "set" => %{"fan_speed" => speed}}

  defp draft(json) do
    {:ok, rule} = Rule.parse(json)
    RuleDraft.from_rule(rule, @capabilities)
  end

  defp above(than), do: %{"of" => ["bath", "humidity"], "than" => than, "margin" => 0.1}

  test "a rule survives being opened and saved in the form" do
    json =
      json(
        [
          line("a", %{"above" => above(0.7)}, 0.07),
          line("b", %{"above" => above(%{"of" => ["living", "humidity"], "plus" => 0.15})}, 0.29),
          line(
            "c",
            %{
              "any" => [
                %{"is" => %{"of" => ["hall", "smoke"], "value" => true}},
                %{"between" => %{"from" => "23:00", "to" => "07:00"}},
                %{
                  "lasts" => %{
                    "minutes" => 15,
                    "if" => %{
                      "below" => %{
                        "of" => ["living", "temperature"],
                        "than" => 18.5,
                        "margin" => 0.5
                      }
                    }
                  }
                }
              ]
            },
            1.0
          )
        ],
        %{"otherwise" => %{"fan_speed" => 0.2}}
      )

    assert {:ok, draft} = draft(json)

    assert [%{"value" => "7", "conditions" => [%{"than" => "70", "until" => "60"}]} | _] =
             draft["lines"]

    assert RuleDraft.to_json(draft, @capabilities) == {:ok, json}
  end

  test "says what is missing or the wrong way around" do
    assert RuleDraft.to_json(RuleDraft.new(), @capabilities) == {:error, :incomplete}

    {:ok, draft} = draft(json([line("a", %{"above" => above(0.7)}, 0.8)]))
    %{"lines" => [%{"conditions" => [%{"id" => id}]}]} = draft

    change = fn changes ->
      RuleDraft.merge(draft, %{"lines" => %{"a" => %{"conditions" => %{id => changes}}}})
      |> RuleDraft.to_json(@capabilities)
    end

    assert change.(%{"until" => "80"}) == {:error, {:until, 1}}
    assert change.(%{"until" => ""}) == {:error, :incomplete}
    assert change.(%{"minutes" => "-1"}) == {:error, :incomplete}
    assert change.(%{"of" => "hall/smoke"}) == {:error, :incomplete}
    assert {:ok, _} = change.(%{"minutes" => "0"})
  end

  test "keeps what an input that is not shown had" do
    {:ok, draft} = draft(json([line("a", %{"above" => above(0.7)}, 0.8)]))
    %{"lines" => [%{"conditions" => [%{"id" => id}]}]} = draft
    put = &RuleDraft.merge(&1, %{"lines" => %{"a" => %{"conditions" => %{id => %{"of" => &2}}}}})

    assert draft |> put.("time") |> put.("bath/humidity") == draft
  end

  test "leaves a device that is gone to be chosen again" do
    json = json([line("a", %{"above" => above(0.7)}, 0.8)])
    {:ok, rule} = Rule.parse(json)
    {:ok, draft} = RuleDraft.from_rule(rule, Map.delete(@capabilities, {"bath", "humidity"}))

    assert %{"lines" => [%{"value" => "80", "conditions" => [%{"of" => ""}]}]} = draft
  end

  test "refuses a rule it could only show in part" do
    nested = %{"all" => [%{"any" => [%{"above" => above(0.7)}]}]}
    assert draft(json([line("a", nested, 0.8)])) == :error
  end
end
