defmodule Huismus.Home do
  @moduledoc """
  The core: the devices integrations announce, the state of their
  capabilities, and the events changes fire. It knows no protocol.

  Integrations speak in their own device uids; the core maps each
  `{entry, uid}` to a device id of its own, which rules refer to, and keeps
  that in the database with the name and the area the user gave the device.
  Changes are broadcast on the `"home"` topic as `{:state_changed, ...}`,
  `{:availability_changed, ...}`, `{:device_updated, id}`,
  `{:device_status_changed, ...}` and `:areas_changed`.

  Writes go through this process, so they keep their order; reads come
  straight from its ETS tables, so a busy integration never blocks the page.
  """
  use GenServer

  require Logger

  alias Huismus.Home.{Area, Device, Kind}
  alias Huismus.Repo

  @topic "home"
  @devices :huismus_home_devices
  @ids :huismus_home_ids
  @states :huismus_home_states

  @never_reported %{value: nil, last_changed: nil, last_reported: nil}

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
  Gives a device the user's own `name` and an `area_id`. Without a name it is
  called as its integration announces it.
  """
  def describe(device_id, attrs), do: GenServer.call(__MODULE__, {:describe, device_id, attrs})

  @doc "Every area by name, also those without a device."
  def areas, do: Area |> Repo.all() |> Enum.sort_by(&String.downcase(&1.name))

  @doc "Adds an area, or gives the one that has this name already."
  def add_area(name), do: GenServer.call(__MODULE__, {:add_area, name})

  def rename_area(area_id, name), do: GenServer.call(__MODULE__, {:rename_area, area_id, name})

  @doc "Deletes an area. Its devices stay, without an area."
  def delete_area(area_id), do: GenServer.call(__MODULE__, {:delete_area, area_id})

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
  Every device that is not removed. Each has its `name`, the user's
  (`own_name`) or else the `announced_name`, its `area` or nil, its `status`
  (`:active` or `:missing`), `available`, which is false behind a hub that cannot be
  reached, and its capabilities with their `key`, their `Kind` narrowed by
  the capability, and their `state`. The `value` in it is nil while it is not
  known, such as before the first report.
  """
  def devices do
    devices = for {_id, device} <- :ets.tab2list(@devices), device.status != :removed, do: device
    by_id = Map.new(devices, &{&1.id, &1})

    for device <- devices do
      hub = by_id[device.via && lookup_id(device.entry, device.via)]
      available = device.available != false and (hub == nil or hub.available != false)

      capabilities =
        for capability <- device.capabilities,
            do: Map.put(capability, :state, state(device.id, capability.key) || @never_reported)

      Map.merge(device, %{
        name: device.own_name || device.announced_name,
        capabilities: capabilities,
        available: available
      })
    end
  end

  @doc """
  Whether a device of `devices/0` can be reached, and so reports what it does
  and takes commands. One that is gone, nil, cannot.
  """
  def reachable?(%{available: true, status: :active}), do: true
  def reachable?(_device), do: false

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
    known =
      case lookup(lookup_id(entry, device.uid)) do
        nil -> load(entry, device.uid)
        old -> Map.take(old, [:id, :own_name, :area, :available])
      end

    put_device(
      Map.merge(known, %{
        entry: entry,
        uid: device.uid,
        via: device[:via],
        announced_name: device.name,
        capabilities: Enum.flat_map(device.capabilities, &capability(entry, device, &1)),
        status: :active
      })
    )

    broadcast({:device_updated, known.id})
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

  def handle_call({:describe, id, attrs}, _from, state) do
    result =
      with %{} = device <- lookup(id) || {:error, :unknown_device},
           %{} = saved <- Repo.get(Device, id) || {:error, :unknown_device},
           {:ok, saved} <- saved |> Device.changeset(attrs) |> existing_area() |> Repo.update() do
        put_device(Map.merge(device, said_by_user(saved)))
        broadcast({:device_updated, id})
      end

    {:reply, result, state}
  end

  def handle_call({:add_area, name}, _from, state) do
    changeset = Area.changeset(%Area{}, name)
    name = Ecto.Changeset.get_field(changeset, :name)

    result =
      with nil <- name && Repo.get_by(Area, name: name),
           {:ok, area} <- Repo.insert(changeset) do
        broadcast(:areas_changed)
        {:ok, area}
      else
        %Area{} = area -> {:ok, area}
        error -> error
      end

    {:reply, result, state}
  end

  def handle_call({:rename_area, id, name}, _from, state) do
    result =
      with %Area{} = area <- Repo.get(Area, id) || {:error, :unknown_area},
           {:ok, area} <- area |> Area.changeset(name) |> Repo.update(),
           do: put_area(id, area)

    {:reply, result, state}
  end

  def handle_call({:delete_area, id}, _from, state) do
    {:ok, _area} = Repo.delete(%Area{id: id}, allow_stale: true)
    {:reply, put_area(id, nil), state}
  end

  # It may have been deleted on another page.
  defp existing_area(changeset) do
    id = Ecto.Changeset.get_field(changeset, :area_id)

    if id == nil or Repo.get(Area, id),
      do: changeset,
      else: Ecto.Changeset.add_error(changeset, :area_id, "is gone")
  end

  defp put_area(id, area) do
    for {_id, %{area: %{id: ^id}} = device} <- :ets.tab2list(@devices),
        do: put_device(%{device | area: area})

    broadcast(:areas_changed)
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

  # What the database knows about a device that is announced for the first
  # time since the start.
  defp load(entry, uid) do
    saved =
      Repo.get_by(Device, entry: entry, uid: uid) ||
        Repo.insert!(%Device{entry: entry, uid: uid})

    :ets.insert(@ids, {{entry, uid}, saved.id})
    Map.merge(%{id: saved.id, available: nil}, said_by_user(saved))
  end

  defp said_by_user(saved),
    do: %{own_name: saved.name, area: Repo.preload(saved, :area, force: true).area}

  defp lookup(id) do
    case :ets.lookup(@devices, id) do
      [{_id, device}] -> device
      [] -> nil
    end
  end

  defp put_device(device), do: :ets.insert(@devices, {device.id, device})

  defp fetch(entry, uid) do
    case lookup(lookup_id(entry, uid)) do
      nil ->
        Logger.warning("#{entry} reported for #{inspect(uid)}, which it never announced")
        :error

      device ->
        {:ok, device}
    end
  end

  defp set_available(%{available: available?}, available?), do: :ok

  defp set_available(device, available?) do
    put_device(%{device | available: available?})
    at = DateTime.utc_now()
    broadcast({:availability_changed, %{device_id: device.id, available: available?, at: at}})
  end

  defp set_status(device, status) do
    put_device(%{device | status: status})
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
