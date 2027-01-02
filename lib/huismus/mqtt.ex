defmodule Huismus.Mqtt do
  @moduledoc """
  Home Assistant MQTT Discovery integration over the shared embedded broker
  (`Huismus.Mqtt.Broker`).

  Discovers devices published under `<prefix>/<component>/[<node_id>/]<object_id>/config`
  (default prefix `"homeassistant"`), announces them to `Huismus.Home`, tracks
  availability and state in memory (nothing is written to disk), and routes
  commands back through `Huismus.Mqtt.Broker`.

  Status updates are broadcast as `{:mqtt, status}` on `"mqtt:<entry>"`.
  """
  @behaviour Huismus.Integration

  use GenServer

  require Logger

  alias Huismus.{Home, Integration}
  alias Huismus.Mqtt.{Broker, Discovery}

  @default_entry "mqtt"
  @default_prefix "homeassistant"
  @max_recent_topics 1_000

  @impl Huismus.Integration
  def configured?, do: Integration.Entries.enabled?(@default_entry)

  @impl Huismus.Integration
  def manifest do
    %{
      id: @default_entry,
      name: "MQTT",
      kinds: []
    }
  end

  @impl Huismus.Integration
  def child_spec(opts \\ []) do
    entry = Keyword.get(opts, :entry, @default_entry)

    %{
      id: {__MODULE__, entry},
      start: {__MODULE__, :start_link, [opts]}
    }
  end

  def start_link(opts \\ []) do
    entry = Keyword.get(opts, :entry, @default_entry)
    GenServer.start_link(__MODULE__, opts, name: via(entry))
  end

  @doc "Registry via-tuple for the MQTT Discovery process of `entry`."
  def via(entry \\ @default_entry), do: Integration.via(__MODULE__, entry)

  @doc "Subscribes to live status updates (`{:mqtt, status}`) for `entry`."
  def subscribe(entry \\ @default_entry),
    do: Phoenix.PubSub.subscribe(Huismus.PubSub, pubsub_topic(entry))

  @doc "Returns the current in-memory broker and discovery status for `entry`."
  def status(entry \\ @default_entry), do: GenServer.call(via(entry), :status)

  @doc "Resets in-memory discovery state for `entry` (used in tests)."
  def reset(entry \\ @default_entry), do: GenServer.call(via(entry), :reset)

  @impl Huismus.Integration
  def command(entry \\ @default_entry, uid, values)
      when is_map(values) and map_size(values) > 0 do
    case GenServer.call(via(entry), {:prepare_command, uid, values}) do
      {:ok, commands} -> publish_commands(commands)
      error -> error
    end
  end

  defp publish_commands(commands) do
    Enum.reduce_while(commands, :ok, fn {topic, payload}, :ok ->
      case Broker.publish(topic, payload, %{qos: 0}) do
        {:ok, 0} -> {:halt, {:error, :unavailable}}
        {:ok, _count} -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  @impl true
  def init(opts) do
    entry = Keyword.get(opts, :entry, @default_entry)
    home = Keyword.get(opts, :home, Home)

    prefix =
      Keyword.get(
        opts,
        :prefix,
        Application.get_env(:huismus, :mqtt_discovery_prefix, @default_prefix)
      )

    Home.register_entry(entry, __MODULE__, home)
    Home.disconnected(entry, home)

    self_pid = self()
    :ok = Broker.register(fn event -> GenServer.cast(self_pid, {:broker, event}) end)

    state = %{
      entry: entry,
      home: home,
      prefix: prefix,
      clients: MapSet.new(),
      entities: %{},
      devices: %{},
      recent_topics: %{},
      seq: 0,
      last_seen: nil
    }

    {:ok, state, {:continue, :birth}}
  end

  @impl true
  def handle_continue(:birth, state) do
    publish_birth(state.prefix)
    broadcast(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, status_snapshot(state), state}

  def handle_call(:reset, _from, state) do
    state = %{
      state
      | entities: %{},
        devices: %{},
        recent_topics: %{},
        seq: 0,
        last_seen: nil
    }

    broadcast(state)
    {:reply, :ok, state}
  end

  def handle_call({:prepare_command, uid, values}, _from, state) do
    case state.devices[uid] do
      nil -> {:reply, {:error, :unavailable}, state}
      %{key_map: key_map} -> {:reply, Discovery.build_commands(key_map, values), state}
    end
  end

  @impl true
  def handle_cast({:broker, {:connect, client_id}}, state) do
    state = %{state | clients: MapSet.put(state.clients, client_id)}
    broadcast(state)
    {:noreply, state}
  end

  def handle_cast({:broker, {:disconnect, client_id}}, state) do
    state = %{state | clients: MapSet.delete(state.clients, client_id)}
    broadcast(state)
    {:noreply, state}
  end

  def handle_cast({:broker, {:subscribe, topics, _client_id}}, state) do
    if Enum.any?(topics, &birth_subscription?(&1, state.prefix)) do
      publish_birth(state.prefix)
    end

    {:noreply, state}
  end

  def handle_cast({:broker, {:publish, topic, payload, _opts}}, state) do
    now = DateTime.utc_now()
    seq = state.seq + 1
    state = %{state | last_seen: now, seq: seq}

    state =
      case Discovery.parse_topic(topic, state.prefix) do
        {:ok, meta} -> handle_discovery(state, topic, meta, payload)
        :ignore -> handle_message(state, topic, payload, seq, now)
      end

    broadcast(state)
    {:noreply, state}
  end

  defp handle_discovery(state, topic, meta, payload) do
    old_uid = get_in(state.entities, [topic, :device_uid])

    case Discovery.parse_config(meta, payload) do
      {:ok, entity} ->
        entities = Map.put(state.entities, topic, entity)
        affected = Enum.uniq(Enum.reject([old_uid, entity.device_uid], &is_nil/1))
        sync_devices(%{state | entities: entities}, affected)

      :remove ->
        entities = Map.delete(state.entities, topic)
        affected = Enum.reject([old_uid], &is_nil/1)
        sync_devices(%{state | entities: entities}, affected)

      :ignore ->
        state

      {:error, reason} ->
        Logger.warning("MQTT discovery invalid config on #{topic}: #{inspect(reason)}")
        state
    end
  end

  defp handle_message(state, topic, payload, seq, now) do
    recent = put_recent(state.recent_topics, topic, payload, seq)
    state = %{state | recent_topics: recent}

    for {uid, %{entities: entities, key_map: key_map}} <- state.devices do
      if Enum.any?(entities, fn e -> Enum.any?(e.availability, &(&1.topic == topic)) end) do
        case Discovery.evaluate_availability(entities, state.recent_topics) do
          avail when is_boolean(avail) -> Home.available(state.entry, uid, avail, state.home)
          nil -> :ok
        end
      end

      values = Discovery.extract_report(key_map, topic, payload)

      if values != %{} do
        Home.report(state.entry, uid, values, now, state.home)
      end
    end

    state
  end

  defp sync_devices(state, []), do: state

  defp sync_devices(state, affected_uids) do
    grouped = Enum.group_by(Map.values(state.entities), & &1.device_uid)

    {devices, removed?} =
      Enum.reduce(affected_uids, {state.devices, false}, fn uid, {acc, removed?} ->
        case Map.get(grouped, uid, []) do
          [] ->
            {Map.delete(acc, uid), removed? or Map.has_key?(acc, uid)}

          entities ->
            {announcement, key_map} = Discovery.build_device(entities)
            Home.announce(state.entry, announcement, state.home)

            has_availability? = Enum.any?(entities, &(&1.availability != []))

            if has_availability? do
              case Discovery.evaluate_availability(entities, state.recent_topics) do
                avail when is_boolean(avail) ->
                  Home.available(state.entry, uid, avail, state.home)

                nil ->
                  :ok
              end
            else
              Home.available(state.entry, uid, true, state.home)
            end

            {Map.put(acc, uid, %{entities: entities, key_map: key_map}), removed?}
        end
      end)

    if removed? do
      Home.synced(state.entry, Map.keys(devices), home: state.home)
    end

    %{state | devices: devices}
  end

  defp put_recent(recent, topic, payload, seq) do
    recent = Map.put(recent, topic, {payload, seq})

    if map_size(recent) > @max_recent_topics do
      {oldest_topic, _} = Enum.min_by(recent, fn {_t, {_p, s}} -> s end)
      Map.delete(recent, oldest_topic)
    else
      recent
    end
  end

  defp birth_subscription?(topic, prefix),
    do: topic in ["#{prefix}/status", "#", "+/status", "#{prefix}/#"]

  defp publish_birth(prefix), do: Broker.publish("#{prefix}/status", "online", %{qos: 0})

  defp status_snapshot(state) do
    %{
      port: Broker.port(),
      prefix: state.prefix,
      clients: MapSet.size(state.clients),
      devices: map_size(state.devices),
      last_seen: state.last_seen
    }
  end

  defp broadcast(state),
    do:
      Phoenix.PubSub.broadcast(
        Huismus.PubSub,
        pubsub_topic(state.entry),
        {:mqtt, status_snapshot(state)}
      )

  defp pubsub_topic(entry), do: "mqtt:#{entry}"
end
