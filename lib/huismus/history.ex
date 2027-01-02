defmodule Huismus.History do
  @moduledoc """
  Bounded 5-minute SQLite sensor rollups with 7-day retention.

  Inspired by `mijnverbruik`, timestamps are stored as integer UTC Unix seconds
  and rows are clustered in a `WITHOUT ROWID` table keyed by
  `(device_id, capability_key, bucket)`. Cumulative kinds (`:total` and
  `:total_increasing`) derive period deltas from each slot's first and last
  register values so gaps never lose usage and counter resets clamp to zero.
  """

  alias Huismus.History.Recorder
  alias Huismus.Repo

  @bucket_seconds 300
  @retention_seconds 7 * 86_400

  @type agg :: %{
          min: float(),
          max: float(),
          sum: float(),
          count: pos_integer(),
          first: float(),
          first_at: integer(),
          last: float(),
          last_at: integer()
        }

  @doc "Bucket width in seconds (5 minutes)."
  def bucket_seconds, do: @bucket_seconds

  @doc "Retention period in seconds (7 days)."
  def retention_seconds, do: @retention_seconds

  @doc "Aligns a `DateTime` or UTC Unix timestamp down to its 5-minute bucket."
  def bucket_for(%DateTime{} = dt), do: dt |> DateTime.to_unix() |> bucket_for()

  def bucket_for(unix) when is_integer(unix),
    do: Integer.floor_div(unix, @bucket_seconds) * @bucket_seconds

  @doc "Whether a capability kind should be recorded in history."
  def recordable_kind?(%{type: :number, state_class: state_class})
      when state_class in [:measurement, :total, :total_increasing],
      do: true

  def recordable_kind?(_kind), do: false

  @doc "Builds a single-sample aggregate map."
  def new_bucket(value, at) when is_number(value) do
    unix = to_unix(at)
    float = value / 1

    %{
      min: float,
      max: float,
      sum: float,
      count: 1,
      first: float,
      first_at: unix,
      last: float,
      last_at: unix
    }
  end

  @doc "Merges a single numeric sample into an existing bucket (or `nil`)."
  def merge_sample(nil, value, at), do: new_bucket(value, at)
  def merge_sample(existing, value, at), do: merge_bucket(existing, new_bucket(value, at))

  @doc "Merges two aggregate buckets, preserving `first`/`last` by timestamp."
  def merge_bucket(a, b) do
    {first, first_at} =
      if b.first_at < a.first_at, do: {b.first, b.first_at}, else: {a.first, a.first_at}

    {last, last_at} =
      if b.last_at >= a.last_at, do: {b.last, b.last_at}, else: {a.last, a.last_at}

    %{
      min: min(a.min, b.min),
      max: max(a.max, b.max),
      sum: a.sum + b.sum,
      count: a.count + b.count,
      first: first,
      first_at: first_at,
      last: last,
      last_at: last_at
    }
  end

  @upsert_sql """
  INSERT INTO history_buckets (
    device_id, capability_key, bucket,
    min, max, sum, count,
    first, first_at, last, last_at
  ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)
  ON CONFLICT (device_id, capability_key, bucket) DO UPDATE SET
    min = MIN(history_buckets.min, excluded.min),
    max = MAX(history_buckets.max, excluded.max),
    sum = history_buckets.sum + excluded.sum,
    count = history_buckets.count + excluded.count,
    first = CASE
      WHEN excluded.first_at < history_buckets.first_at THEN excluded.first
      ELSE history_buckets.first
    END,
    first_at = MIN(history_buckets.first_at, excluded.first_at),
    last = CASE
      WHEN excluded.last_at >= history_buckets.last_at THEN excluded.last
      ELSE history_buckets.last
    END,
    last_at = MAX(history_buckets.last_at, excluded.last_at)
  """

  @doc "Upserts a map of `%{{device_id, capability_key, bucket} => agg}` in one transaction."
  def record_buckets(buckets) when map_size(buckets) == 0, do: :ok

  def record_buckets(buckets) when is_map(buckets) do
    {:ok, :ok} =
      Repo.transaction(fn ->
        for {{device_id, capability_key, bucket}, agg} <- buckets do
          Repo.query!(@upsert_sql, [
            device_id,
            capability_key,
            bucket,
            agg.min,
            agg.max,
            agg.sum,
            agg.count,
            agg.first,
            agg.first_at,
            agg.last,
            agg.last_at
          ])
        end

        :ok
      end)

    :ok
  end

  @doc "Records a single sample directly into SQLite."
  def record_sample(device_id, capability_key, value, at \\ DateTime.utc_now())
      when is_binary(device_id) and is_binary(capability_key) and is_number(value) do
    unix = to_unix(at)
    bucket = bucket_for(unix)
    record_buckets(%{{device_id, capability_key, bucket} => new_bucket(value, unix)})
  end

  @doc "Deletes buckets older than the 7-day retention window."
  def prune(now \\ DateTime.utc_now()) do
    cutoff = bucket_for(to_unix(now) - @retention_seconds)
    %{num_rows: count} = Repo.query!("DELETE FROM history_buckets WHERE bucket < ?1", [cutoff])
    count
  end

  @select_sql """
  SELECT capability_key, bucket, min, max, sum, count, first, first_at, last, last_at
  FROM history_buckets
  WHERE device_id = ?1 AND bucket >= ?2 AND bucket <= ?3
  ORDER BY capability_key ASC, bucket ASC
  """

  @doc """
  Loads history series for all recordable capabilities of `device` over
  `:day` (24 hours) or `:week` (7 days), merging unflushed in-memory buckets
  from `Huismus.History.Recorder`.
  """
  def for_device(device, range \\ :day, opts \\ []) when range in [:day, :week] do
    recordable = Enum.filter(device.capabilities, &recordable_kind?(&1.kind))

    if recordable == [] do
      %{}
    else
      now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
      pending_table = Keyword.get(opts, :pending_table, Recorder.default_table())
      window = window_seconds(range)
      now_unix = to_unix(now)
      from_unix = bucket_for(now_unix - window)
      to_unix = bucket_for(now_unix)

      %{rows: rows} = Repo.query!(@select_sql, [device.id, from_unix, to_unix])

      db_buckets =
        Enum.reduce(rows, %{}, fn [
                                    key,
                                    bucket,
                                    min_v,
                                    max_v,
                                    sum_v,
                                    count,
                                    first,
                                    first_at,
                                    last,
                                    last_at
                                  ],
                                  acc ->
          agg = %{
            min: min_v / 1,
            max: max_v / 1,
            sum: sum_v / 1,
            count: count,
            first: first / 1,
            first_at: first_at,
            last: last / 1,
            last_at: last_at
          }

          Map.put(acc, {key, bucket}, agg)
        end)

      merged =
        device.id
        |> Recorder.pending_for_device(pending_table)
        |> Enum.reduce(db_buckets, fn {{key, bucket}, agg}, acc ->
          if bucket >= from_unix and bucket <= to_unix do
            Map.update(acc, {key, bucket}, agg, &merge_bucket(&1, agg))
          else
            acc
          end
        end)

      by_key =
        merged
        |> Enum.group_by(fn {{key, _bucket}, _agg} -> key end, fn {{_key, bucket}, agg} ->
          {bucket, agg}
        end)

      for cap <- recordable,
          entries = Map.get(by_key, cap.key, []),
          entries != [],
          into: %{} do
        sorted = Enum.sort_by(entries, &elem(&1, 0))
        {cap.key, build_series(cap.kind, sorted, range, window, now_unix)}
      end
    end
  end

  defp build_series(%{state_class: :measurement} = kind, sorted, range, window, now_unix) do
    points =
      case range do
        :day ->
          Enum.map(sorted, fn {bucket, agg} -> {bucket, agg.sum / agg.count} end)

        :week ->
          sorted
          |> Enum.group_by(fn {bucket, _agg} -> Integer.floor_div(bucket, 1_800) * 1_800 end)
          |> Enum.map(fn {slot, items} ->
            {sum, count} =
              Enum.reduce(items, {0.0, 0}, fn {_b, agg}, {s, c} ->
                {s + agg.sum, c + agg.count}
              end)

            {slot, sum / count}
          end)
          |> Enum.sort_by(&elem(&1, 0))
      end

    {min_v, max_v, total_sum, total_count} =
      Enum.reduce(sorted, {nil, nil, 0.0, 0}, fn {_b, agg}, {lo, hi, s, c} ->
        {
          if(lo == nil, do: agg.min, else: min(lo, agg.min)),
          if(hi == nil, do: agg.max, else: max(hi, agg.max)),
          s + agg.sum,
          c + agg.count
        }
      end)

    %{
      state_class: :measurement,
      kind: kind,
      points: points,
      min: min_v,
      max: max_v,
      avg: total_sum / total_count,
      window: window,
      now: now_unix,
      gap_threshold: if(range == :day, do: 7_200, else: 21_600)
    }
  end

  defp build_series(%{state_class: state_class} = kind, sorted, range, window, now_unix)
       when state_class in [:total, :total_increasing] do
    {period, slot_count} = if range == :day, do: {3_600, 24}, else: {86_400, 7}
    last_slot = Integer.floor_div(now_unix, period) * period
    first_slot = last_slot - (slot_count - 1) * period

    slots =
      sorted
      |> Enum.group_by(fn {bucket, _agg} -> Integer.floor_div(bucket, period) * period end)
      |> Map.new(fn {slot, items} ->
        combined =
          items
          |> Enum.map(&elem(&1, 1))
          |> Enum.reduce(&merge_bucket(&2, &1))

        {slot, combined}
      end)

    bars =
      for slot <- first_slot..last_slot//period do
        value =
          case Map.get(slots, slot) do
            nil ->
              nil

            current ->
              target =
                case Map.get(slots, slot + period) do
                  nil -> current.last
                  next -> next.first
                end

              max(target - current.first, 0.0)
          end

        %{bucket: slot, value: value}
      end

    total =
      bars
      |> Enum.map(&(&1.value || 0.0))
      |> Enum.sum()

    %{
      state_class: state_class,
      kind: kind,
      bars: bars,
      total: total,
      window: window,
      now: now_unix
    }
  end

  defp window_seconds(:day), do: 86_400
  defp window_seconds(:week), do: 7 * 86_400

  defp to_unix(%DateTime{} = dt), do: DateTime.to_unix(dt)
  defp to_unix(unix) when is_integer(unix), do: unix
end
