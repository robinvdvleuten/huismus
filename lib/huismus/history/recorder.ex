defmodule Huismus.History.Recorder do
  @moduledoc """
  Subscribes to `Huismus.Home` state changes, aggregates numeric samples for
  capabilities with a `state_class` into 5-minute buckets in memory, flushes
  them periodically to SQLite, and prunes expired buckets hourly.

  Unflushed buckets are mirrored into a public-read ETS table so device pages
  show fresh readings immediately without waiting for the next flush.
  """
  use GenServer

  require Logger

  alias Huismus.{History, Home}

  @default_table :huismus_history_pending
  @default_flush_ms 30_000
  @default_prune_ms :timer.hours(1)

  def default_table, do: @default_table

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  @doc "Flushes all pending in-memory buckets to SQLite synchronously."
  def flush(server \\ __MODULE__), do: GenServer.call(server, :flush)

  @doc "Reads unflushed pending buckets for `device_id` as `%{{key, bucket} => agg}`."
  def pending_for_device(device_id, table \\ @default_table) do
    case :ets.whereis(table) do
      :undefined ->
        %{}

      tid ->
        :ets.match_object(tid, {{device_id, :_, :_}, :_})
        |> Map.new(fn {{_device_id, key, bucket}, agg} -> {{key, bucket}, agg} end)
    end
  end

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    home = Keyword.get(opts, :home, Home)
    topic = Keyword.get(opts, :topic)
    table = Keyword.get(opts, :table, @default_table)
    flush_ms = Keyword.get(opts, :flush_ms, @default_flush_ms)
    prune_ms = Keyword.get(opts, :prune_ms, @default_prune_ms)

    ensure_table(table)

    if topic do
      Phoenix.PubSub.subscribe(Huismus.PubSub, topic)
    else
      Home.subscribe()
    end

    schedule(:flush, flush_ms)
    schedule(:prune, prune_ms)

    {:ok,
     %{
       home: home,
       table: table,
       flush_ms: flush_ms,
       prune_ms: prune_ms,
       pending: %{}
     }}
  end

  @impl true
  def handle_call(:flush, _from, state) do
    {:reply, :ok, flush_pending(state)}
  end

  @impl true
  def handle_info(
        {:state_changed, %{device_id: id, key: key, new: value, at: %DateTime{} = at}},
        state
      )
      when is_number(value) do
    {:noreply, record_event(state, id, key, value, at)}
  end

  def handle_info(:flush, state) do
    schedule(:flush, state.flush_ms)
    {:noreply, flush_pending(state)}
  end

  def handle_info(:prune, state) do
    schedule(:prune, state.prune_ms)
    History.prune()
    {:noreply, state}
  end

  def handle_info(_event, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    try do
      flush_pending(state)
    rescue
      error -> Logger.warning("history flush on shutdown failed: #{inspect(error)}")
    catch
      :exit, reason -> Logger.warning("history flush on shutdown exited: #{inspect(reason)}")
    end

    :ok
  end

  defp record_event(state, device_id, key, value, at) do
    unix = DateTime.to_unix(at)
    cutoff = System.os_time(:second) - History.retention_seconds()

    with true <- unix >= cutoff,
         %{} = device <- Home.device(device_id, state.home),
         %{} = cap <- Enum.find(device.capabilities, &(&1.key == key)),
         true <- History.recordable_kind?(cap.kind) do
      bucket = History.bucket_for(unix)
      bucket_key = {device_id, key, bucket}
      agg = History.merge_sample(Map.get(state.pending, bucket_key), value, unix)
      :ets.insert(state.table, {bucket_key, agg})
      %{state | pending: Map.put(state.pending, bucket_key, agg)}
    else
      _ -> state
    end
  end

  defp flush_pending(%{pending: pending} = state) when map_size(pending) == 0, do: state

  defp flush_pending(state) do
    :ok = History.record_buckets(state.pending)
    :ets.delete_all_objects(state.table)
    %{state | pending: %{}}
  end

  defp schedule(msg, ms) when is_integer(ms) and ms > 0, do: Process.send_after(self(), msg, ms)
  defp schedule(_msg, _ms), do: :ok

  defp ensure_table(table) do
    if :ets.whereis(table) == :undefined do
      :ets.new(table, [:named_table, :protected, read_concurrency: true])
    end

    :ok
  end
end
