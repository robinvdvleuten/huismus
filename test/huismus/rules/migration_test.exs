defmodule Huismus.Rules.MigrationTest do
  use ExUnit.Case, async: true

  alias Huismus.Rules.Rule

  @migrations "priv/repo/migrations"

  test "a rule of the first version keeps its meaning" do
    [{module, _}] =
      Code.require_file("#{@migrations}/20261222200000_let_rules_set_several_devices.exs")

    humid = %{"above" => %{"of" => ["bath", "humidity"], "than" => 0.7, "margin" => 0.1}}

    old = %{
      "version" => 1,
      "kind" => "while",
      "target" => %{"device" => "itho", "keys" => ["fan_speed"]},
      "lines" => [%{"id" => "a", "if" => humid, "set" => %{"fan_speed" => 0.8}}],
      "otherwise" => %{"fan_speed" => 0.2}
    }

    set = &%{"itho" => %{"fan_speed" => &1}}
    assert {:ok, %Rule{} = rule} = old |> module.convert() |> Rule.parse()
    assert [%{id: "a", set: line}] = rule.lines
    assert {line, rule.otherwise} == {set.(0.8), set.(0.2)}

    assert {:ok, %Rule{otherwise: otherwise}} =
             old |> Map.put("otherwise", nil) |> module.convert() |> Rule.parse()

    assert otherwise == %{}

    later = %{"version" => 3, "kind" => "when"}
    assert module.convert(later) == later
  end
end
