defmodule Huismus.HistoryTest do
  use Huismus.DataCase, async: false

  alias Huismus.History
  alias Huismus.Home
  alias Huismus.Home.Kind

  defmodule FakeIntegration do
    @behaviour Huismus.Integration
    def configured?, do: true
    def manifest, do: %{id: "history-test", name: "History Test", kinds: []}
    def child_spec(_opts), do: %{id: __MODULE__, start: {Agent, :start_link, [fn -> :ok end]}}
    def command(_entry, _uid, _values), do: :ok
  end

  setup do
    home = :"history_home_#{System.unique_integer([:positive])}"
    topic = "history_home:#{System.unique_integer([:positive])}"
    start_supervised!({Home, name: home, topic: topic})
    Home.register_entry("history-test", FakeIntegration, home)

    Home.announce(
      "history-test",
      %{
        uid: "sensor-1",
        name: "Living Room",
        capabilities: [
          %{key: "temperature", kind: "temperature"},
          %{key: "energy", kind: "energy"},
          %{key: "smoke", kind: "smoke"},
          %{key: "on", kind: "on"}
        ]
      },
      home
    )

    [device] = Home.devices(home)
    %{device: device, home: home}
  end

  test "bucket alignment and recordable kind filtering" do
    assert History.bucket_for(0) == 0
    assert History.bucket_for(299) == 0
    assert History.bucket_for(300) == 300

    assert History.bucket_for(~U[2027-01-01 12:07:45Z]) ==
             DateTime.to_unix(~U[2027-01-01 12:05:00Z])

    assert History.recordable_kind?(Kind.of(%{kind: "temperature"}))
    assert History.recordable_kind?(Kind.of(%{kind: "humidity"}))
    assert History.recordable_kind?(Kind.of(%{kind: "energy"}))
    assert History.recordable_kind?(Kind.of(%{kind: "power"}))
    assert History.recordable_kind?(Kind.of(%{kind: "illuminance"}))

    refute History.recordable_kind?(Kind.of(%{kind: "smoke"}))
    refute History.recordable_kind?(Kind.of(%{kind: "on"}))
    refute History.recordable_kind?(Kind.of(%{kind: "position"}))
    refute History.recordable_kind?(Kind.of(%{kind: "button"}))
    refute History.recordable_kind?(Kind.of(%{kind: "thermostat_mode"}))
  end

  test "aggregates samples in the same bucket including out-of-order arrivals", %{device: device} do
    base = DateTime.to_unix(~U[2027-01-01 12:00:00Z])

    :ok = History.record_sample(device.id, "temperature", 20.0, base + 60)
    :ok = History.record_sample(device.id, "temperature", 24.0, base + 120)
    # Earlier timestamp updates first/first_at without touching last.
    :ok = History.record_sample(device.id, "temperature", 18.0, base + 10)
    # Middle timestamp updates min/max/sum/count without touching first or last.
    :ok = History.record_sample(device.id, "temperature", 26.0, base + 90)
    # Later timestamp updates last/last_at.
    :ok = History.record_sample(device.id, "temperature", 22.0, base + 180)

    %{rows: [[min_v, max_v, sum_v, count, first, first_at, last, last_at]]} =
      Repo.query!(
        """
        SELECT min, max, sum, count, first, first_at, last, last_at
        FROM history_buckets
        WHERE device_id = ?1 AND capability_key = 'temperature' AND bucket = ?2
        """,
        [device.id, base]
      )

    assert min_v == 18.0
    assert max_v == 26.0
    assert sum_v == 110.0
    assert count == 5
    assert first == 18.0
    assert first_at == base + 10
    assert last == 22.0
    assert last_at == base + 180
  end

  test "queries measurement series for 24h and downsamples 7d to 30-min buckets", %{
    device: device
  } do
    now = ~U[2027-01-08 12:00:00Z]
    now_unix = DateTime.to_unix(now)

    # Two 5-min buckets inside the same 30-min slot (11:00..11:30).
    slot = DateTime.to_unix(~U[2027-01-08 11:00:00Z])
    :ok = History.record_sample(device.id, "temperature", 20.0, slot)
    :ok = History.record_sample(device.id, "temperature", 22.0, slot + 300)
    # One bucket 3 days ago.
    three_days_ago = now_unix - 3 * 86_400
    :ok = History.record_sample(device.id, "temperature", 15.0, three_days_ago)

    day_series = History.for_device(device, :day, now: now)["temperature"]
    assert day_series.state_class == :measurement
    assert length(day_series.points) == 2
    assert day_series.min == 20.0
    assert day_series.max == 22.0
    assert day_series.avg == 21.0

    week_series = History.for_device(device, :week, now: now)["temperature"]
    assert week_series.state_class == :measurement
    # 11:00 and 11:05 collapse into one 30-min point of 21.0; plus 3 days ago.
    assert length(week_series.points) == 2
    assert {slot, 21.0} in week_series.points
    assert week_series.min == 15.0
    assert week_series.max == 22.0
  end

  test "derives cumulative deltas for total_increasing and clamps resets to zero", %{
    device: device
  } do
    now = ~U[2027-01-08 12:30:00Z]
    h10 = DateTime.to_unix(~U[2027-01-08 10:00:00Z])
    h11 = DateTime.to_unix(~U[2027-01-08 11:00:00Z])
    h12 = DateTime.to_unix(~U[2027-01-08 12:00:00Z])

    # Hour 10: 100.0 -> 101.5 (next hour starts at 102.0 -> delta 2.0)
    :ok = History.record_sample(device.id, "energy", 100.0, h10 + 60)
    :ok = History.record_sample(device.id, "energy", 101.5, h10 + 600)
    # Hour 11: 102.0 -> 103.0 (next hour resets to 0.5 -> clamped to 0.0)
    :ok = History.record_sample(device.id, "energy", 102.0, h11 + 60)
    :ok = History.record_sample(device.id, "energy", 103.0, h11 + 600)
    # Hour 12: counter reset 0.5 -> 1.25 (last hour uses last - first = 0.75)
    :ok = History.record_sample(device.id, "energy", 0.5, h12 + 60)
    :ok = History.record_sample(device.id, "energy", 1.25, h12 + 600)

    series = History.for_device(device, :day, now: now)["energy"]
    assert series.state_class == :total_increasing
    assert length(series.bars) == 24

    by_bucket = Map.new(series.bars, &{&1.bucket, &1.value})
    assert by_bucket[h10] == 2.0
    assert by_bucket[h11] == 0.0
    assert by_bucket[h12] == 0.75
    assert_in_delta series.total, 2.75, 0.001

    week = History.for_device(device, :week, now: now)["energy"]
    assert length(week.bars) == 7
  end

  test "prune deletes buckets older than 7 days and keeps recent ones", %{device: device} do
    now = ~U[2027-01-08 12:00:00Z]
    now_unix = DateTime.to_unix(now)

    :ok = History.record_sample(device.id, "temperature", 10.0, now_unix - 8 * 86_400)
    :ok = History.record_sample(device.id, "temperature", 20.0, now_unix - 6 * 86_400)

    assert History.prune(now) == 1
    series = History.for_device(device, :week, now: now)["temperature"]
    assert series.min == 20.0
  end
end
