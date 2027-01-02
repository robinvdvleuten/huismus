defmodule Huismus.History.RecorderTest do
  use Huismus.DataCase, async: false

  alias Huismus.History
  alias Huismus.History.Recorder
  alias Huismus.Home

  defmodule FakeIntegration do
    @behaviour Huismus.Integration
    def configured?, do: true
    def manifest, do: %{id: "recorder-test", name: "Recorder Test", kinds: []}
    def child_spec(_opts), do: %{id: __MODULE__, start: {Agent, :start_link, [fn -> :ok end]}}
    def command(_entry, _uid, _values), do: :ok
  end

  setup do
    id = System.unique_integer([:positive])
    home = :"recorder_home_#{id}"
    topic = "recorder_home:#{id}"
    recorder = :"recorder_#{id}"
    table = :"recorder_pending_#{id}"

    start_supervised!({Home, name: home, topic: topic})
    Home.register_entry("recorder-test", FakeIntegration, home)

    Home.announce(
      "recorder-test",
      %{
        uid: "sensor-1",
        name: "Hall",
        capabilities: [
          %{key: "temperature", kind: "temperature"},
          %{key: "energy", kind: "energy"},
          %{key: "smoke", kind: "smoke"},
          %{key: "on", kind: "on"}
        ]
      },
      home
    )

    pid =
      start_supervised!(
        {Recorder,
         name: recorder, home: home, topic: topic, table: table, flush_ms: 0, prune_ms: 0}
      )

    [device] = Home.devices(home)
    %{home: home, recorder: recorder, pid: pid, table: table, device: device}
  end

  test "exposes pending samples immediately, flushes to SQLite, and skips non-recordable kinds",
       context do
    %{home: home, recorder: recorder, pid: pid, table: table, device: device} = context
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    old = DateTime.add(now, -8 * 86_400, :second)

    Home.report(
      "recorder-test",
      "sensor-1",
      %{"temperature" => 19.5, "smoke" => false, "on" => true},
      now,
      home
    )

    Home.report(
      "recorder-test",
      "sensor-1",
      %{"temperature" => 21.5},
      DateTime.add(now, 1, :second),
      home
    )

    Home.report("recorder-test", "sensor-1", %{"energy" => 42.0}, now, home)
    # Too old for retention: ignored.
    Home.report("recorder-test", "sensor-1", %{"temperature" => 5.0}, old, home)

    _ = :sys.get_state(pid)

    # Visible via pending ETS before flush.
    pending = Recorder.pending_for_device(device.id, table)
    assert map_size(pending) == 2

    live =
      History.for_device(device, :day, now: DateTime.add(now, 1, :second), pending_table: table)

    assert live["temperature"].min == 19.5
    assert live["temperature"].max == 21.5
    assert live["energy"].state_class == :total_increasing
    refute Map.has_key?(live, "smoke")
    refute Map.has_key?(live, "on")

    # Flush persists to SQLite and clears pending ETS.
    assert :ok = Recorder.flush(recorder)
    assert Recorder.pending_for_device(device.id, table) == %{}

    %{rows: [[count]]} =
      Repo.query!("SELECT COUNT(*) FROM history_buckets WHERE device_id = ?1", [device.id])

    assert count == 2
  end

  test "handles periodic :flush and :prune messages cleanly", context do
    %{home: home, pid: pid, table: table, device: device} = context
    now = DateTime.utc_now() |> DateTime.truncate(:second)
    old = DateTime.add(now, -9 * 86_400, :second)

    :ok = History.record_sample(device.id, "temperature", 12.0, old)
    Home.report("recorder-test", "sensor-1", %{"temperature" => 20.0}, now, home)
    _ = :sys.get_state(pid)

    send(pid, :flush)
    send(pid, :prune)
    _ = :sys.get_state(pid)

    assert Recorder.pending_for_device(device.id, table) == %{}

    %{rows: [[count]]} =
      Repo.query!("SELECT COUNT(*) FROM history_buckets WHERE device_id = ?1", [device.id])

    assert count == 1
  end
end
