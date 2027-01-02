defmodule Huismus.Home do
  @moduledoc """
  The core: the devices integrations announce, the state of their
  capabilities, and the events changes fire. It knows no protocol.

  Integrations speak in their own device uids; the core maps each
  `{entry, uid}` to a device id of its own, which rules refer to, and keeps
  that in the database with the name and the area the user gave the device.
  Changes are broadcast on the `"home"` topic as `{:state_changed, ...}`,
  `{:availability_changed, ...}`, `{:device_updated, id}`,
  `{:device_status_changed, ...}` and `:areas_changed`. Per-device updates are
  also broadcast on `"home:device:<id>"`.

  Writes go through this process, so they keep their order; reads come
  straight from its ETS tables, so a busy integration never blocks the page.
  Instances can be named independently (e.g. in isolated tests).
  """
  use GenServer

  require Logger

  alias Huismus.Home.{Area, Device, Kind}
  alias Huismus.Repo

  @default_topic "home"
  @instances :huismus_home_instances

  @never_reported %{value: nil, last_changed: nil, last_reported: nil}

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    topic = Keyword.get(opts, :topic, @default_topic)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, %{name: name, topic: topic}, gen_opts)
  end

  def subscribe do
    %{topic: topic} = tables!(__MODULE__)

    if Process.get({__MODULE__, :subscribed, topic}) do
      :ok
    else
      Process.put({__MODULE__, :subscribed, topic}, true)
      Phoenix.PubSub.subscribe(Huismus.PubSub, topic)
    end
  end

  @doc "Subscribes to events for a single device (and area changes)."
  def subscribe(device_id, home \\ __MODULE__) do
    %{topic: topic} = tables!(home)
    Phoenix.PubSub.subscribe(Huismus.PubSub, device_topic(topic, device_id))
    Phoenix.PubSub.subscribe(Huismus.PubSub, areas_topic(topic))
  end

  @doc "Registers an integration entry and its manifest kinds with the core."
  def register_entry(entry, module, home \\ __MODULE__),
    do: GenServer.call(home, {:register_entry, entry, module})

  @doc """
  Announces a device of `entry`, or replaces its description:
  `%{uid: uid, name: name, via: hub_uid_or_nil, capabilities: [%{key: key, kind: kind_id}]}`.
  A capability whose kind the core does not know is dropped.
  """
  def announce(entry, device, home \\ __MODULE__),
    do: GenServer.call(home, {:announce, entry, device})

  @doc """
  Says `uids` are all of `entry`'s devices right now; the others are marked
  missing. With `via: hub_uid`, scopes the sync to devices reached through
  that hub.
  """
  def synced(entry, uids, opts \\ [])

  def synced(entry, uids, opts) when is_list(opts) do
    home = Keyword.get(opts, :home, __MODULE__)
    via = Keyword.get(opts, :via)
    GenServer.call(home, {:synced, entry, uids, via})
  end

  @doc """
  Reports capability values of a device, as `%{key => value}`, measured at
  `measured_at`.
  """
  def report(entry, uid, values, measured_at \\ DateTime.utc_now(), home \\ __MODULE__),
    do: GenServer.call(home, {:report, entry, uid, values, measured_at})

  @doc "Says whether a device can be reached."
  def available(entry, uid, available?, home \\ __MODULE__),
    do: GenServer.call(home, {:available, entry, uid, available?})

  @doc """
  Says `entry` has no connection, so none of its devices can be reached until
  `available/3` says otherwise. Those behind a hub follow the hub.
  """
  def disconnected(entry, home \\ __MODULE__),
    do: GenServer.call(home, {:disconnected, entry})

  @doc "Removes every device of `entry`, for when the user removes the entry."
  def remove_entry(entry, home \\ __MODULE__),
    do: GenServer.call(home, {:remove_entry, entry})

  @doc "Removes a device (and any devices reached through it via `via`)."
  def remove_device(entry, uid, home \\ __MODULE__),
    do: GenServer.call(home, {:remove_device, entry, uid})

  @doc """
  Gives a device the user's own `name` and an `area_id`. Without a name it is
  called as its integration announces it.
  """
  def describe(device_id, attrs, home \\ __MODULE__),
    do: GenServer.call(home, {:describe, device_id, attrs})

  @doc "Every area by name, also those without a device."
  def areas, do: Area |> Repo.all() |> Enum.sort_by(&String.downcase(&1.name))

  @doc "Adds an area, or gives the one that has this name already."
  def add_area(name, home \\ __MODULE__), do: GenServer.call(home, {:add_area, name})

  def rename_area(area_id, name, home \\ __MODULE__),
    do: GenServer.call(home, {:rename_area, area_id, name})

  @doc "Deletes an area. Its devices stay, without an area."
  def delete_area(area_id, home \\ __MODULE__), do: GenServer.call(home, {:delete_area, area_id})

  @doc """
  Sets capabilities of a device, as `%{key => value}`, through the
  integration it belongs to. Every value is checked first; when one fails,
  nothing is sent. Runs in the caller, so a slow device never blocks the core.
  """
  def command(device_id, values, home \\ __MODULE__) do
    with {:ok, device} <- fetch_device(device_id, home),
         :ok <- check_command(device, values),
         :ok <- if(reachable?(device), do: :ok, else: {:error, :unavailable}),
         {:ok, module} <- entry_module(device.entry, home) do
      module.command(device.entry, device.uid, values)
    end
  end

  defp fetch_device(device_id, home) do
    case device(device_id, home) do
      nil -> {:error, :unknown_device}
      device -> {:ok, device}
    end
  end

  defp entry_module(entry, home) do
    %{entries: table} = tables!(home)

    case :ets.lookup(table, entry) do
      [{^entry, %{module: module}}] -> {:ok, module}
      [] -> {:error, :unavailable}
    end
  end

  defp check_command(device, values) do
    Enum.find_value(values, :ok, fn {key, value} ->
      case Enum.find(device.capabilities, &(&1.key == key)) do
        nil -> {:error, :unknown_capability}
        capability -> with :ok <- Kind.check_command(capability.kind, value), do: nil
      end
    end)
  end

  @doc "One device by its id, or nil if unknown or removed."
  def device(id, home \\ __MODULE__) do
    tables = tables!(home)

    case lookup(tables, id) do
      %{status: status} = device when status != :removed ->
        hub = device.via && lookup(tables, lookup_id(tables, device.entry, device.via))
        hydrate(tables, device, hub)

      _ ->
        nil
    end
  end

  @doc """
  Every device that is not removed. Each has its `name`, the user's
  (`own_name`) or else the `announced_name`, its `area` or nil, its `status`
  (`:active` or `:missing`), `available`, which is false behind a hub that cannot be
  reached, and its capabilities with their `key`, their `Kind` narrowed by
  the capability, and their `state`. The `value` in it is nil while it is not
  known, such as before the first report.
  """
  def devices(home \\ __MODULE__) do
    tables = tables!(home)

    devices =
      for {_id, device} <- :ets.tab2list(tables.devices), device.status != :removed, do: device

    by_id = Map.new(devices, &{&1.id, &1})

    for device <- devices do
      hub = by_id[device.via && lookup_id(tables, device.entry, device.via)]
      hydrate(tables, device, hub)
    end
  end

  defp hydrate(tables, device, hub) do
    available = device.available != false and (hub == nil or hub.available != false)
    cfg = Map.get(device, :capabilities_config) || %{}

    capabilities =
      for capability <- device.capabilities do
        cap_cfg = Map.get(cfg, capability.key) || %{}

        capability
        |> Map.put(:state, state(tables, device.id, capability.key) || @never_reported)
        |> Map.put(:own_name, cap_cfg["name"])
        |> Map.put(:hidden, cap_cfg["hidden"] == true)
      end

    Map.merge(device, %{
      name: device.own_name || device.announced_name,
      hidden: Map.get(device, :hidden) == true,
      capabilities: capabilities,
      available: available
    })
  end

  @doc "Whether `device` reports what is in `set`, within each kind's tolerance."
  def matches?(device, set) do
    Enum.all?(set, fn {key, value} ->
      case Enum.find(device.capabilities, &(&1.key == key)) do
        %{state: %{value: reported}, kind: kind} -> Kind.matches?(kind, reported, value)
        _ -> false
      end
    end)
  end

  @doc """
  Whether a device of `devices/0` can be reached, and so reports what it does
  and takes commands. One that is gone, nil, cannot.
  """
  def reachable?(%{available: true, status: :active}), do: true
  def reachable?(_device), do: false

  defp state(tables, device_id, key) do
    case :ets.lookup(tables.states, {device_id, key}) do
      [{_key, state}] -> state
      [] -> nil
    end
  end

  defp lookup_id(tables, entry, uid) do
    case :ets.lookup(tables.ids, {entry, uid}) do
      [{_key, id}] -> id
      [] -> nil
    end
  end

  defp tables!(home) do
    case :ets.lookup(@instances, home) do
      [{^home, tables}] -> tables
      [] -> raise ArgumentError, "Huismus.Home instance #{inspect(home)} is not running"
    end
  end

  @doc false
  def ensure_instances_table do
    if :ets.whereis(@instances) == :undefined do
      :ets.new(@instances, [:named_table, :public, read_concurrency: true])
    end

    :ok
  end

  @impl true
  def init(%{name: name, topic: topic}) do
    ensure_instances_table()
    key = name || self()

    tables = %{
      devices: :ets.new(:huismus_home_devices, [:protected, read_concurrency: true]),
      ids: :ets.new(:huismus_home_ids, [:protected, read_concurrency: true]),
      states: :ets.new(:huismus_home_states, [:protected, read_concurrency: true]),
      entries: :ets.new(:huismus_home_entries, [:protected, read_concurrency: true]),
      topic: topic
    }

    if name == __MODULE__, do: Huismus.Settings.load_cache()
    :ets.insert(@instances, {key, tables})
    {:ok, %{key: key, tables: tables}}
  end

  @impl true
  def terminate(_reason, state) do
    if :ets.whereis(@instances) != :undefined do
      :ets.delete(@instances, state.key)
    end

    :ok
  end

  @impl true
  def handle_call({:register_entry, entry, module}, _from, state) do
    kinds = Map.new(module.manifest().kinds, &{&1.id, Kind.normalize(&1)})
    :ets.insert(state.tables.entries, {entry, %{module: module, kinds: kinds}})
    {:reply, :ok, state}
  end

  def handle_call({:announce, entry, device}, _from, state) do
    tables = state.tables

    known =
      case lookup(tables, lookup_id(tables, entry, device.uid)) do
        nil -> load(tables, entry, device.uid)
        old -> Map.take(old, [:id, :own_name, :area, :available, :hidden, :capabilities_config])
      end

    put_device(
      tables,
      Map.merge(known, %{
        entry: entry,
        uid: device.uid,
        via: device[:via],
        announced_name: device.name,
        capabilities: Enum.flat_map(device.capabilities, &capability(tables, entry, device, &1)),
        status: :active
      })
    )

    broadcast_device(tables, known.id, {:device_updated, known.id})
    {:reply, :ok, state}
  end

  def handle_call({:synced, entry, uids, via}, _from, state) do
    tables = state.tables

    for {_id, %{entry: ^entry, status: :active} = device} <- :ets.tab2list(tables.devices),
        via == nil or device.via == via,
        device.uid not in uids,
        do: set_status(tables, device, :missing)

    {:reply, :ok, state}
  end

  def handle_call({:report, entry, uid, values, measured_at}, _from, state) do
    with {:ok, device} <- fetch(state.tables, entry, uid, :report) do
      for {key, value} <- values, do: put_value(state.tables, device, key, value, measured_at)
    end

    {:reply, :ok, state}
  end

  def handle_call({:available, entry, uid, available?}, _from, state) do
    with {:ok, device} <- fetch(state.tables, entry, uid, :available),
         do: set_available(state.tables, device, available?)

    {:reply, :ok, state}
  end

  def handle_call({:disconnected, entry}, _from, state) do
    tables = state.tables

    for {_id, %{entry: ^entry, via: nil} = device} <- :ets.tab2list(tables.devices),
        do: set_available(tables, device, false)

    {:reply, :ok, state}
  end

  def handle_call({:remove_entry, entry}, _from, state) do
    tables = state.tables

    for {_id, %{entry: ^entry} = device} <- :ets.tab2list(tables.devices),
        do: set_status(tables, device, :removed)

    {:reply, :ok, state}
  end

  def handle_call({:remove_device, entry, uid}, _from, state) do
    tables = state.tables

    for {_id, %{entry: ^entry} = device} <- :ets.tab2list(tables.devices),
        device.uid == uid or device.via == uid,
        do: set_status(tables, device, :removed)

    {:reply, :ok, state}
  end

  def handle_call({:describe, id, attrs}, _from, state) do
    tables = state.tables

    result =
      with %{} = device <- lookup(tables, id) || {:error, :unknown_device},
           %{} = saved <- Repo.get(Device, id) || {:error, :unknown_device},
           {:ok, saved} <- saved |> Device.changeset(attrs) |> existing_area() |> Repo.update() do
        put_device(tables, Map.merge(device, said_by_user(saved)))
        broadcast_device(tables, id, {:device_updated, id})
      end

    {:reply, result, state}
  end

  def handle_call({:add_area, name}, _from, state) do
    changeset = Area.changeset(%Area{}, name)
    name = Ecto.Changeset.get_field(changeset, :name)

    result =
      with nil <- name && Repo.get_by(Area, name: name),
           {:ok, area} <- Repo.insert(changeset) do
        broadcast_areas(state.tables)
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
           do: put_area(state.tables, id, area)

    {:reply, result, state}
  end

  def handle_call({:delete_area, id}, _from, state) do
    {:ok, _area} = Repo.delete(%Area{id: id}, allow_stale: true)
    {:reply, put_area(state.tables, id, nil), state}
  end

  # It may have been deleted on another page.
  defp existing_area(changeset) do
    id = Ecto.Changeset.get_field(changeset, :area_id)

    if id == nil or Repo.get(Area, id),
      do: changeset,
      else: Ecto.Changeset.add_error(changeset, :area_id, "is gone")
  end

  defp put_area(tables, id, area) do
    for {_id, %{area: %{id: ^id}} = device} <- :ets.tab2list(tables.devices),
        do: put_device(tables, %{device | area: area})

    broadcast_areas(tables)
  end

  defp capability(tables, entry, device, capability) do
    case Kind.of(capability, entry_kinds(tables, entry)) do
      nil ->
        Logger.warning("#{entry} announced #{device.uid} with unknown kind #{capability.kind}")
        []

      kind ->
        announced_name =
          case capability[:name] do
            str when is_binary(str) ->
              case String.trim(str) do
                "" -> nil
                trimmed -> trimmed
              end

            _ ->
              nil
          end

        [%{key: capability.key, kind: kind, announced_name: announced_name}]
    end
  end

  defp entry_kinds(tables, entry) do
    case :ets.lookup(tables.entries, entry) do
      [{^entry, %{kinds: kinds}}] -> kinds
      [] -> %{}
    end
  end

  defp load(tables, entry, uid) do
    saved =
      Repo.get_by(Device, entry: entry, uid: uid) ||
        Repo.insert!(%Device{entry: entry, uid: uid})

    :ets.insert(tables.ids, {{entry, uid}, saved.id})
    Map.merge(%{id: saved.id, available: nil}, said_by_user(saved))
  end

  defp said_by_user(saved) do
    %{
      own_name: saved.name,
      area: Repo.preload(saved, :area, force: true).area,
      hidden: saved.hidden == true,
      capabilities_config: saved.capabilities_config || %{}
    }
  end

  defp lookup(tables, id) do
    case :ets.lookup(tables.devices, id) do
      [{_id, device}] -> device
      [] -> nil
    end
  end

  defp put_device(tables, device), do: :ets.insert(tables.devices, {device.id, device})

  defp fetch(tables, entry, uid, action) do
    case lookup(tables, lookup_id(tables, entry, uid)) do
      nil ->
        Logger.warning("#{entry} sent #{action} for #{inspect(uid)}, which it never announced")
        :error

      device ->
        {:ok, device}
    end
  end

  defp set_available(_tables, %{available: available?}, available?), do: :ok

  defp set_available(tables, device, available?) do
    put_device(tables, %{device | available: available?})
    at = DateTime.utc_now()
    event = {:availability_changed, %{device_id: device.id, available: available?, at: at}}
    broadcast_device(tables, device.id, event)

    for {_id, %{entry: entry, via: via, id: child_id}} <- :ets.tab2list(tables.devices),
        entry == device.entry and via == device.uid do
      Phoenix.PubSub.broadcast(Huismus.PubSub, device_topic(tables.topic, child_id), event)
    end

    :ok
  end

  defp set_status(tables, device, status) do
    put_device(tables, %{device | status: status})

    broadcast_device(
      tables,
      device.id,
      {:device_status_changed, %{device_id: device.id, status: status}}
    )
  end

  defp put_value(tables, device, key, value, at) do
    capability = Enum.find(device.capabilities, &(&1.key == key))

    case capability && Kind.check(capability.kind, value) do
      nil ->
        Logger.warning("#{device.entry} reported #{inspect(key)}, which #{device.uid} lacks")

      :ok ->
        store(tables, device, key, capability.kind, value, at)

      # A device may overshoot its range, so the value is kept.
      {:error, :out_of_range} ->
        Logger.warning("#{device.uid} #{key} is out of range (#{inspect(value)})")
        store(tables, device, key, capability.kind, value, at)

      {:error, reason} ->
        Logger.warning("dropped #{device.uid} #{key}: #{reason} (#{inspect(value)})")
    end
  end

  # shortcut: no kind is sensitive yet. The first that is needs redaction in
  # logs and broadcasts.
  defp store(tables, device, key, %{type: :event}, value, at) do
    old = state(tables, device.id, key)

    if old != nil and DateTime.compare(at, old.last_reported) == :lt do
      :ok
    else
      put_state(tables, device, key, %{value: value, last_changed: at, last_reported: at})
      broadcast_change(tables, device, key, old && old.value, value, at)
    end
  end

  defp store(tables, device, key, _kind, value, at) do
    old = state(tables, device.id, key)

    cond do
      old == nil ->
        put_state(tables, device, key, %{value: value, last_changed: at, last_reported: at})
        broadcast_change(tables, device, key, nil, value, at)

      DateTime.compare(at, old.last_reported) == :lt ->
        :ok

      old.value != value ->
        put_state(tables, device, key, %{value: value, last_changed: at, last_reported: at})
        broadcast_change(tables, device, key, old.value, value, at)

      true ->
        put_state(tables, device, key, %{old | last_reported: at})
    end
  end

  defp put_state(tables, device, key, state),
    do: :ets.insert(tables.states, {{device.id, key}, state})

  defp broadcast_change(tables, device, key, old, new, at) do
    event = {:state_changed, %{device_id: device.id, key: key, old: old, new: new, at: at}}
    broadcast_device(tables, device.id, event)
  end

  defp broadcast_device(tables, device_id, message) do
    Phoenix.PubSub.broadcast(Huismus.PubSub, tables.topic, message)
    Phoenix.PubSub.broadcast(Huismus.PubSub, device_topic(tables.topic, device_id), message)
  end

  defp broadcast_areas(tables) do
    Phoenix.PubSub.broadcast(Huismus.PubSub, tables.topic, :areas_changed)
    Phoenix.PubSub.broadcast(Huismus.PubSub, areas_topic(tables.topic), :areas_changed)
  end

  defp device_topic(topic, device_id), do: "#{topic}:device:#{device_id}"
  defp areas_topic(topic), do: "#{topic}:areas"
end
