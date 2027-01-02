defmodule HuismusWeb.AttentionTest do
  use ExUnit.Case, async: true

  alias Huismus.Home.Kind
  alias HuismusWeb.Attention

  @at ~U[2026-01-01 12:00:00Z]

  defp device(id, values, fields \\ %{}) do
    capabilities =
      for {key, value} <- values do
        state = %{value: value, last_changed: @at, last_reported: value != nil && @at}
        state = if value == nil, do: %{state | last_reported: nil}, else: state
        %{key: key, kind: Kind.of(%{kind: key}), state: state}
      end

    Map.merge(
      %{id: id, uid: id, entry: "e", via: nil, name: id, area: nil}
      |> Map.merge(%{
        status: :active,
        available: true,
        capabilities: capabilities
      }),
      fields
    )
  end

  defp list(devices, needed \\ []),
    do: for(item <- Attention.list(devices, needed), do: {item.device.id, item.level, item.texts})

  test "leaves out what is fine" do
    assert list([device("t", %{"humidity" => 0.9, "battery" => 0.16, "problem" => false})]) == []
    # Nobody waits for this one.
    assert list([device("t", %{"humidity" => nil, "battery" => nil})]) == []
  end

  test "has an alarm first, also when it can no longer be reached" do
    lost = device("smoke", %{"smoke" => true}, %{available: false})
    low = device("a", %{"battery" => 0.15})

    assert [
             {"smoke", :alarm, ["Smoke", "Cannot be reached. Last heard at " <> _]},
             {"a", :trouble, ["Battery 15 %"]}
           ] =
             list([low, lost])
  end

  test "has an alarm that says nothing, and what a rule needs" do
    assert list([device("s", %{"smoke" => nil})]) == [{"s", :trouble, ["Smoke unknown"]}]

    assert list([device("t", %{"humidity" => nil})], [{"t", "humidity"}]) ==
             [{"t", :trouble, ["Humidity unknown, and a rule needs it"]}]
  end

  test "names only the hub when everything behind it is gone too" do
    gone = &Map.merge(&1, %{available: false})
    hub = gone.(device("hub", %{}))
    behind = for id <- ["a", "b"], do: gone.(device(id, %{"humidity" => 0.5}, %{via: "hub"}))
    assert list([hub | behind]) == [{"hub", :trouble, ["Cannot be reached."]}]
    assert [{"a", _, _}, {"b", _, _}] = list([%{hub | available: true} | behind])
  end

  test "treats water_leak as an alarm" do
    assert list([device("leak", %{"water_leak" => true})]) == [{"leak", :alarm, ["Water leak"]}]
    assert list([device("leak", %{"water_leak" => false})]) == []
  end
end
