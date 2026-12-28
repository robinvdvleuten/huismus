defmodule Huismus.Rules.MemoryTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Huismus.Rules.{Engine, Memory}

  test "round-trips engine memory through versioned JSON" do
    t0 = ~U[2026-12-28 10:00:00Z]
    t1 = ~U[2026-12-28 10:05:00Z]

    memory = %{
      lines: %{
        {1, "a"} => %{
          if:
            {:all,
             [
               {:above, {"d1", "humidity"}, 0.7, 0.1},
               {:lasts, 10, {:below, {"d1", "temperature"}, {{"d2", "temperature"}, -2}, 0.5}},
               {:is, {"d3", "smoke"}, true},
               {:between, ~T[23:00:00], ~T[07:00:00]}
             ]},
          holds: true,
          seen: %{[0] => true, [1] => t0, [:if, 1] => true},
          unknown_since: t1
        }
      },
      devices: %{
        "d1" => %{by: {1, "a"}, set: %{"fan_speed" => 0.8}, done: false},
        "d2" => %{by: {2, :otherwise}, set: %{"position" => 0.0}, done: true},
        "d3" => %{by: nil, set: nil, done: true}
      },
      alarms: [{"d3", "smoke"}]
    }

    encoded = Memory.encode(memory)
    assert %{"version" => 1} = JSON.decode!(encoded)
    assert Memory.decode(encoded) == memory
  end

  test "falls back to empty memory on unknown or corrupt data" do
    log =
      capture_log(fn ->
        assert Memory.decode(~s|{"version": 99}|) == Engine.new()
        assert Memory.decode("not json") == Engine.new()
      end)

    assert log =~ "could not decode rule memory"
  end
end
