defmodule Huismus.Home do
  @moduledoc """
  The core: the devices integrations announce, the state of their
  capabilities, and the events changes fire. It knows no protocol.

  Integrations speak in their own device uids; the core maps each
  `{entry, uid}` to a device id of its own, which names, rooms and history
  will refer to. Changes are broadcast on the `"home"` topic as
  `{:state_changed, ...}`, `{:availability_changed, ...}`,
  `{:device_updated, id}` and `{:device_status_changed, ...}`.

  Writes go through this process, so they keep their order; reads come
  straight from its ETS tables, so a busy integration never blocks the page.
  """
  use GenServer

  require Logger

  alias Huismus.Home.Kind

  @topic "home"
  @devices :huismus_home_devices
  @ids :huismus_home_ids
  @states :huismus_home_states

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @topic)

  # shortcut: an entry is named after its integration, as each has one;
  # give entries ids of their own once an integration can have several.

  @doc """
  Announces a device of `entry`, or replaces its description:
  `%{uid: uid, name: name, via: hub_uid_or_nil, capabilities: [%{key: key, kind: kind_id}]}`.
  A capability whose kind the core does not know is dropped.
  """
  def announce(entry, device), do: GenServer.call(__MODULE__, {:announce, entry, device})

  @doc "Says these are all of `entry`'s devices; the others are marked missing."
  def synced(entry, uids), do: GenServer.call(__MODULE__, {:synced, entry, uids})

  @doc """
  Reports capability values of a device, as `%{key => value}`, measured at
  `measured_at`.
  """
  def report(entry, uid, values, measured_at \\ DateTime.utc_now()),
    do: GenServer.call(__MODULE__, {:report, entry, uid, values, measured_at})

  @doc "Says whether a device can be reached."
  def available(entry, uid, available?),
    do: GenServer.call(__MODULE__, {:available, entry, uid, available?})

  @doc """
  Says `entry` has no connection, so none of its devices can be reached until
  `available/3` says otherwise. Those behind a hub follow the hub.
  """
  def disconnected(entry), do: GenServer.call(__MODULE__, {:disconnected, entry})

  @doc "Removes every device of `entry`, for when the user removes the entry."
  def remove_entry(entry), do: GenServer.call(__MODULE__, {:remove_entry, entry})

  @doc """
  Sets capabilities of a device, as `%{key => value}`, through the
  integration it belongs to. Every value is checked first; when one fails,
  nothing is sent. Runs in the caller, so a slow device never blocks the core.
  """
  def command(device_id, values) do
    with {:ok, device} <- find(device_id),
         :ok <- check_command(device, values) do
      Huismus.Integration.get(device.entry).command(device.uid, values)
    end
  end

  defp find(device_id) do
    case Enum.find(devices(), &(&1.id == device_id)) do
      nil -> {:error, :unknown_device}
      device -> {:ok, device}
    end
  end

  defp check_command(device, values) do
    Enum.find_value(values, :ok, fn {key, value} ->
      capability = Enum.find(device.capabilities, &(&1.key == key))

      cond do
        capability == nil -> {:error, :unknown_capability}
        not capability.kind.settable -> {:error, :not_settable}
        value == nil -> {:error, :invalid_value}
        not device.available -> {:error, :unavailable}
        true -> with :ok <- Kind.check(capability.kind, value), do: nil
      end
    end)
  end

  @doc """
  Every device that is not removed. Each has its `status` (`:active` or
  `:missing`), `available`, which is false behind a hub that cannot be
  reached, and its capabilities with their `key`, their `Kind` narrowed by
  the capability, and their `state`.
  """
  def devices do
    devices = for {_id, device} <- :ets.tab2list(@devices), device.status != :removed, do: device
    by_id = Map.new(devices, &{&1.id, &1})

    for device <- devices do
      hub = by_id[device.via && lookup_id(device.entry, device.via)]
      available = device.available != false and (hub == nil or hub.available != false)

      capabilities =
        for capability <- device.capabilities,
            do: Map.put(capability, :state, state(device.id, capability.key))

      %{device | capabilities: capabilities, available: available}
    end
  end

  defp state(device_id, key) do
    case :ets.lookup(@states, {device_id, key}) do
      [{_key, state}] -> state
      [] -> nil
    end
  end

  defp lookup_id(entry, uid) do
    case :ets.lookup(@ids, {entry, uid}) do
      [{_key, id}] -> id
      [] -> nil
    end
  end

  @impl true
  def init(nil) do
    for table <- [@devices, @ids, @states],
        do: :ets.new(table, [:named_table, :protected, read_concurrency: true])

    {:ok, nil}
  end

  @impl true
  def handle_call({:announce, entry, device}, _from, state) do
    # shortcut: device ids are made anew at every start; keep them in a
    # registry file once names, rooms or history refer to them.
    id = lookup_id(entry, device.uid) || new_id(entry, device.uid)

    available =
      case :ets.lookup(@devices, id) do
        [{_id, old}] -> old.available
        [] -> nil
      end

    :ets.insert(
      @devices,
      {id,
       %{
         id: id,
         entry: entry,
         uid: device.uid,
         via: device[:via],
         name: device.name,
         capabilities: Enum.flat_map(device.capabilities, &capability(entry, device, &1)),
         available: available,
         status: :active
       }}
    )

    broadcast({:device_updated, id})
    {:reply, :ok, state}
  end

  def handle_call({:synced, entry, uids}, _from, state) do
    for {_id, %{entry: ^entry, status: :active} = device} <- :ets.tab2list(@devices),
        device.uid not in uids,
        do: set_status(device, :missing)

    {:reply, :ok, state}
  end

  def handle_call({:report, entry, uid, values, measured_at}, _from, state) do
    with {:ok, device} <- fetch(entry, uid) do
      for {key, value} <- values, do: put_value(device, key, value, measured_at)
    end

    {:reply, :ok, state}
  end

  def handle_call({:available, entry, uid, available?}, _from, state) do
    with {:ok, device} <- fetch(entry, uid), do: set_available(device, available?)
    {:reply, :ok, state}
  end

  def handle_call({:disconnected, entry}, _from, state) do
    for {_id, %{entry: ^entry, via: nil} = device} <- :ets.tab2list(@devices),
        do: set_available(device, false)

    {:reply, :ok, state}
  end

  def handle_call({:remove_entry, entry}, _from, state) do
    for {_id, %{entry: ^entry} = device} <- :ets.tab2list(@devices),
        do: set_status(device, :removed)

    {:reply, :ok, state}
  end

  defp capability(entry, device, capability) do
    case Kind.of(capability) do
      nil ->
        Logger.warning("#{entry} announced #{device.uid} with unknown kind #{capability.kind}")
        []

      kind ->
        [%{key: capability.key, kind: kind}]
    end
  end

  defp new_id(entry, uid) do
    id = "d" <> Base.encode32(:crypto.strong_rand_bytes(10), case: :lower, padding: false)
    :ets.insert(@ids, {{entry, uid}, id})
    id
  end

  defp fetch(entry, uid) do
    with id when id != nil <- lookup_id(entry, uid),
         [{_id, device}] <- :ets.lookup(@devices, id) do
      {:ok, device}
    else
      _ ->
        Logger.warning("#{entry} reported for #{inspect(uid)}, which it never announced")
        :error
    end
  end

  defp set_available(%{available: available?}, available?), do: :ok

  defp set_available(device, available?) do
    :ets.insert(@devices, {device.id, %{device | available: available?}})
    at = DateTime.utc_now()
    broadcast({:availability_changed, %{device_id: device.id, available: available?, at: at}})
  end

  defp set_status(device, status) do
    :ets.insert(@devices, {device.id, %{device | status: status}})
    broadcast({:device_status_changed, %{device_id: device.id, status: status}})
  end

  defp put_value(device, key, value, at) do
    capability = Enum.find(device.capabilities, &(&1.key == key))

    case capability && Kind.check(capability.kind, value) do
      nil ->
        Logger.warning("#{device.entry} reported #{inspect(key)}, which #{device.uid} lacks")

      :ok ->
        store(device, key, value, at)

      # A device may overshoot its range, so the value is kept.
      {:error, :out_of_range} ->
        Logger.warning("#{device.uid} #{key} is out of range (#{inspect(value)})")
        store(device, key, value, at)

      {:error, reason} ->
        Logger.warning("dropped #{device.uid} #{key}: #{reason} (#{inspect(value)})")
    end
  end

  # shortcut: no kind is an :event or sensitive yet. The first that is needs
  # an event broadcast on every report, or redaction in logs and broadcasts.
  defp store(device, key, value, at) do
    old = state(device.id, key)

    cond do
      old == nil ->
        put_state(device, key, %{value: value, last_changed: at, last_reported: at})
        broadcast_change(device, key, nil, value, at)

      DateTime.compare(at, old.last_reported) == :lt ->
        :ok

      old.value != value ->
        put_state(device, key, %{value: value, last_changed: at, last_reported: at})
        broadcast_change(device, key, old.value, value, at)

      true ->
        put_state(device, key, %{old | last_reported: at})
    end
  end

  defp put_state(device, key, state), do: :ets.insert(@states, {{device.id, key}, state})

  defp broadcast_change(device, key, old, new, at) do
    broadcast({:state_changed, %{device_id: device.id, key: key, old: old, new: new, at: at}})
  end

  defp broadcast(message), do: Phoenix.PubSub.broadcast(Huismus.PubSub, @topic, message)
end
