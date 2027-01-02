defmodule HuismusWeb.RuleDraftTest do
  use ExUnit.Case, async: true

  alias Huismus.Home.Kind
  alias Huismus.Rules.Rule
  alias HuismusWeb.RuleDraft

  @capabilities Map.new(
                  [
                    {{"fan", "fan_speed"}, "fan_speed"},
                    {{"curtain", "position"}, "position"},
                    {{"bath", "humidity"}, "humidity"},
                    {{"living", "humidity"}, "humidity"},
                    {{"living", "temperature"}, "temperature"},
                    {{"hall", "smoke"}, "smoke"}
                  ],
                  fn {{device, _key} = of, kind} ->
                    {of, %{kind: Kind.of(%{kind: kind}), device: device}}
                  end
                )

  defp json(lines, otherwise \\ %{}) do
    Map.merge(otherwise, %{
      "version" => 1,
      "kind" => "while",
      "lines" => lines
    })
  end

  defp line(id, condition, speed), do: %{"id" => id, "if" => condition, "set" => fan(speed)}
  defp fan(speed), do: %{"fan" => %{"fan_speed" => speed}}

  defp draft(json) do
    {:ok, rule} = Rule.parse(json)
    RuleDraft.from_rule(rule, @capabilities)
  end

  defp above(than), do: %{"of" => ["bath", "humidity"], "than" => than, "margin" => 0.1}

  defp cond_params(draft, changes) do
    [line] = draft.lines
    [cond_item] = line.conditions

    %{
      "lines" => %{
        "0" => %{
          "id" => line.id,
          "conditions" => %{"0" => Map.put(changes, "id", cond_item.id)}
        }
      }
    }
  end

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
        %{"otherwise" => Map.put(fan(0.2), "curtain", %{"position" => 1.0})}
      )

    json = put_in(json, ["lines", Access.at(0), "set", "curtain"], %{"position" => 0.5})
    assert {:ok, draft} = draft(json)

    assert [
             %{
               settings: [%{value: "50"}, %{value: "7"}],
               conditions: [%{than: "70", until: "60"}]
             }
             | _
           ] = draft.lines

    assert RuleDraft.to_json(draft, @capabilities) == {:ok, json}
  end

  test "says what is missing or the wrong way around, with paths" do
    assert {:error, [{[:line, _id, :set], :incomplete}]} =
             RuleDraft.to_json(RuleDraft.new(), @capabilities)

    {:ok, draft} = draft(json([line("a", %{"above" => above(0.7)}, 0.8)]))

    change = fn changes ->
      draft
      |> RuleDraft.apply_params(cond_params(draft, changes))
      |> RuleDraft.to_json(@capabilities)
    end

    assert change.(%{"until" => "80"}) == {:error, [{[:line, "a", :if], :until}]}
    assert change.(%{"until" => ""}) == {:error, [{[:line, "a", :if], :incomplete}]}
    assert change.(%{"minutes" => "-1"}) == {:error, [{[:line, "a", :if], :incomplete}]}
    assert change.(%{"of" => "hall/smoke"}) == {:error, [{[:line, "a", :if], :incomplete}]}
    assert {:ok, _} = change.(%{"minutes" => "0"})
  end

  test "adds and removes devices, in a line and in the otherwise" do
    {:ok, draft} = draft(json([line("a", %{"above" => above(0.7)}, 0.8)]))
    draft = RuleDraft.add_setting(draft, "a")
    assert {:error, [{[:line, "a", :set], :incomplete}]} = RuleDraft.to_json(draft, @capabilities)

    [%{settings: [first_s, second_s]}] = draft.lines

    put = fn changes ->
      RuleDraft.apply_params(draft, %{
        "lines" => %{
          "0" => %{
            "id" => "a",
            "settings" => %{
              "0" => %{"id" => first_s.id},
              "1" => Map.put(changes, "id", second_s.id)
            }
          }
        }
      })
    end

    twice = put.(%{"of" => "fan/fan_speed", "value" => "20"})
    assert RuleDraft.to_json(twice, @capabilities) == {:error, [{[:line, "a", :set], :twice}]}

    both = put.(%{"of" => "curtain/position", "value" => "0"})
    assert {:ok, %{"lines" => [%{"set" => set}]}} = RuleDraft.to_json(both, @capabilities)
    assert set == Map.put(fan(0.8), "curtain", %{"position" => 0.0})

    # Another line is for the same devices, and so is the otherwise.
    of = fn settings -> Enum.map(settings, & &1.of) end
    %{lines: [_, added]} = RuleDraft.add_line(both)
    assert of.(added.settings) == ["fan/fan_speed", "curtain/position"]
    both = both |> RuleDraft.add_setting(nil) |> RuleDraft.add_setting(nil)
    assert of.(both.otherwise) == ["fan/fan_speed", "curtain/position"]

    [first, second] = both.otherwise

    both =
      both
      |> RuleDraft.delete_setting(nil, first.id)
      |> RuleDraft.delete_setting("a", second_s.id)

    assert both.otherwise == [second]
    assert [%{settings: [%{of: "fan/fan_speed"}]}] = both.lines
  end

  test "keeps what an input that is not shown had" do
    {:ok, draft} = draft(json([line("a", %{"above" => above(0.7)}, 0.8)]))
    put = &RuleDraft.apply_params(&1, cond_params(&1, %{"of" => &2}))

    assert draft |> put.("time") |> put.("bath/humidity") == draft
  end

  test "compares with a fixed value again when the other has another unit" do
    condition = %{"above" => above(%{"of" => ["living", "humidity"], "plus" => 0})}
    {:ok, draft} = draft(json([line("a", condition, 0.8)]))

    than = fn of ->
      params = cond_params(draft, %{"of" => of, "than" => "20", "until" => "10"})

      {:ok, %{"lines" => [%{"if" => %{"above" => above}}]}} =
        draft |> RuleDraft.apply_params(params) |> RuleDraft.to_json(@capabilities)

      above["than"]
    end

    assert %{"of" => ["living", "humidity"]} = than.("bath/humidity")
    assert than.("living/temperature") == 20.0
    # Nor with itself.
    assert than.("living/humidity") == 0.2
  end

  test "leaves a device that is gone to be chosen again" do
    json = json([line("a", %{"above" => above(0.7)}, 0.8)])
    {:ok, rule} = Rule.parse(json)
    {:ok, draft} = RuleDraft.from_rule(rule, Map.delete(@capabilities, {"bath", "humidity"}))

    assert %{lines: [%{settings: [%{value: "80"}], conditions: [%{of: ""}]}]} = draft
  end

  test "refuses a rule it could only show in part" do
    nested = %{"all" => [%{"any" => [%{"above" => above(0.7)}]}]}
    assert draft(json([line("a", nested, 0.8)])) == :error
  end

  test "round-trips sun bounds and days of week" do
    json =
      json([
        line(
          "a",
          %{
            "all" => [
              %{
                "between" => %{
                  "from" => %{"sun" => "sunset", "offset" => -30},
                  "to" => "23:30"
                }
              },
              %{"days" => ["mon", "tue", "fri"]}
            ]
          },
          0.5
        )
      ])

    assert {:ok, d} = draft(json)
    assert RuleDraft.to_json(d, @capabilities) == {:ok, json}
  end
end
