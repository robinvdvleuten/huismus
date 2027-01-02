defmodule Huismus.Matter.Bridge.Device do
  @moduledoc """
  The endpoints Huismus shows as a Matter bridge: a Root Node (endpoint 0),
  an Aggregator (endpoint 1), and dynamically managed bridged device endpoints
  (endpoint >= 2) owned by `Huismus.Matter.Bridge.Sync`.

  Implements the `MatterEx.Device` runtime contract directly so endpoints can
  be added and removed at runtime without restarting the bridge node. Endpoint
  0 and 1 keep static atom process names (as `MatterEx` calls `Process.whereis/1`
  on endpoint 0 clusters); dynamic endpoints use `ClusterRegistry` via-tuples.
  """

  use Supervisor

  @reporting __MODULE__.Reporting
  @cluster_registry __MODULE__.ClusterRegistry
  @endpoints_sup __MODULE__.EndpointsSupervisor
  @table :huismus_matter_bridge_endpoints
  @event_store :"#{__MODULE__}.ep0.event_store"

  @root_device_type 0x0016
  @aggregator_device_type 0x000E

  @ep0_clusters [
    MatterEx.Cluster.Descriptor,
    MatterEx.Cluster.BasicInformation,
    MatterEx.Cluster.GeneralCommissioning,
    MatterEx.Cluster.OperationalCredentials,
    MatterEx.Cluster.AccessControl,
    MatterEx.Cluster.NetworkCommissioning,
    MatterEx.Cluster.GeneralDiagnostics,
    MatterEx.Cluster.TimeSynchronization,
    MatterEx.Cluster.ICDManagement,
    MatterEx.Cluster.ApplePrivate,
    MatterEx.Cluster.AdminCommissioning,
    MatterEx.Cluster.GroupKeyManagement
  ]

  @ep1_clusters [MatterEx.Cluster.Descriptor]

  @ep0_cluster_ids Enum.map(@ep0_clusters, & &1.cluster_id())
  @ep1_cluster_ids Enum.map(@ep1_clusters, & &1.cluster_id())

  @ep0_cluster_map Map.new(@ep0_clusters, &{&1.cluster_id(), &1})
  @ep1_cluster_map Map.new(@ep1_clusters, &{&1.cluster_id(), &1})

  @ep0_names Map.new(
               @ep0_clusters,
               &{&1.cluster_name(), :"#{__MODULE__}.ep0.#{&1.cluster_name()}"}
             )
             |> Map.put(:event_store, @event_store)
  @ep1_names Map.new(
               @ep1_clusters,
               &{&1.cluster_name(), :"#{__MODULE__}.ep1.#{&1.cluster_name()}"}
             )

  @doc "Commissioning identity matching this bridge's MatterEx declaration."
  def identity do
    [
      vendor: :test,
      product: :matter_example,
      device_name: "Huismus",
      device_type: @aggregator_device_type
    ]
  end

  def start_link(opts \\ []), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :public, read_concurrency: true])

    children =
      [
        {Registry, keys: :duplicate, name: @reporting},
        {Registry, keys: :unique, name: @cluster_registry},
        %{id: @event_store, start: {MatterEx.IM.EventStore, :start_link, [[name: @event_store]]}}
      ] ++
        static_cluster_specs(0, @ep0_clusters) ++
        static_cluster_specs(1, @ep1_clusters) ++
        [{DynamicSupervisor, name: @endpoints_sup, strategy: :one_for_one}]

    Supervisor.init(children, strategy: :one_for_one)
  end

  # ── MatterEx device contract ───────────────────────────────────────────────

  def __endpoint_ids__ do
    MapSet.new([0, 1 | dynamic_endpoints()])
  end

  def __endpoint_id__(:root), do: 0
  def __endpoint_id__(:aggregator), do: 1
  def __endpoint_id__(ep) when ep in [0, 1], do: ep

  def __endpoint_id__(ep) when is_integer(ep) and ep >= 2 do
    if lookup(ep) != nil, do: ep
  end

  def __endpoint_id__(_other), do: nil

  def __cluster_ids__(ep_ref) do
    case __endpoint_id__(ep_ref) do
      0 -> @ep0_cluster_ids
      1 -> @ep1_cluster_ids
      nil -> []
      ep -> with %{cluster_ids: ids} <- lookup(ep), do: ids, else: (_ -> [])
    end
  end

  def __cluster_module__(ep_ref, cluster_id) do
    case __endpoint_id__(ep_ref) do
      0 -> Map.get(@ep0_cluster_map, cluster_id)
      1 -> Map.get(@ep1_cluster_map, cluster_id)
      nil -> nil
      ep -> with %{clusters: map} <- lookup(ep), do: Map.get(map, cluster_id)
    end
  end

  def __process_name__(ep_ref, cluster_name) do
    case __endpoint_id__(ep_ref) do
      0 ->
        Map.get(@ep0_names, cluster_name)

      1 ->
        Map.get(@ep1_names, cluster_name)

      nil ->
        nil

      ep ->
        with %{cluster_names: names} <- lookup(ep),
             true <- MapSet.member?(names, cluster_name) do
          via(ep, cluster_name)
        else
          _ -> nil
        end
    end
  end

  def read_attribute(ep_ref, cluster_name, attr_name) do
    with {:ok, ep} <- resolve_endpoint(ep_ref),
         {:ok, name} <- resolve_process(ep, cluster_name) do
      GenServer.call(name, {:read_attribute, attr_name})
    end
  end

  def write_attribute(ep_ref, cluster_name, attr_name, value) do
    with {:ok, ep} <- resolve_endpoint(ep_ref),
         {:ok, name} <- resolve_process(ep, cluster_name) do
      GenServer.call(name, {:write_attribute, attr_name, value})
    end
  end

  def update_attribute(ep_ref, cluster_name, attr_name, value) do
    with {:ok, ep} <- resolve_endpoint(ep_ref),
         {:ok, name} <- resolve_process(ep, cluster_name) do
      GenServer.call(name, {:update_attribute, attr_name, value})
    end
  end

  def invoke_command(ep_ref, cluster_name, cmd_name, params \\ %{}) do
    with {:ok, ep} <- resolve_endpoint(ep_ref),
         {:ok, name} <- resolve_process(ep, cluster_name) do
      GenServer.call(name, {:invoke_command, cmd_name, params})
    end
  end

  # ── Dynamic endpoint management ────────────────────────────────────────────

  @doc "Returns sorted dynamic endpoint IDs currently registered (>= 2)."
  def dynamic_endpoints do
    if :ets.whereis(@table) == :undefined do
      []
    else
      @table
      |> :ets.tab2list()
      |> Enum.filter(fn {_ep, entry} -> Map.get(entry, :active, true) end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()
    end
  end

  @doc """
  Starts a bridged endpoint `ep_id` with `device_types` and `cluster_modules`,
  applies `initial_attrs` (`%{{cluster_name, attr_name} => value}`), registers
  it in ETS, and updates root/aggregator `PartsList`.
  """
  def add_endpoint(ep_id, device_types, cluster_modules, initial_attrs \\ %{})
      when is_integer(ep_id) and ep_id >= 2 do
    clusters =
      Enum.uniq([
        MatterEx.Cluster.Descriptor,
        Huismus.Matter.Bridge.BridgedDeviceBasicInformation
        | cluster_modules
      ])

    cluster_ids = Enum.map(clusters, & &1.cluster_id())
    cluster_map = Map.new(clusters, &{&1.cluster_id(), &1})
    cluster_names = MapSet.new(clusters, & &1.cluster_name())

    children =
      for mod <- clusters do
        opts =
          [
            name: via(ep_id, mod.cluster_name()),
            endpoint: ep_id,
            event_store: @event_store,
            reporting: @reporting
          ] ++ dynamic_cluster_opts(mod, device_types, cluster_ids)

        %{id: {ep_id, mod.cluster_name()}, start: {mod, :start_link, [opts]}}
      end

    spec = %{
      id: {:endpoint, ep_id},
      type: :supervisor,
      restart: :temporary,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]}
    }

    with {:ok, sup_pid} <- DynamicSupervisor.start_child(@endpoints_sup, spec) do
      for {{cluster_name, attr_name}, value} <- initial_attrs,
          MapSet.member?(cluster_names, cluster_name) do
        :ok = GenServer.call(via(ep_id, cluster_name), {:update_attribute, attr_name, value})
      end

      entry = %{
        clusters: cluster_map,
        cluster_ids: cluster_ids,
        cluster_names: cluster_names,
        sup: sup_pid,
        active: true
      }

      :ets.insert(@table, {ep_id, entry})
      refresh_parts_lists()
      :ok
    end
  end

  @doc "Removes bridged endpoint `ep_id`, updates `PartsList`, and stops its clusters."
  def remove_endpoint(ep_id) when is_integer(ep_id) and ep_id >= 2 do
    case lookup(ep_id) do
      nil ->
        :ok

      %{sup: sup_pid} = entry ->
        # Hide the endpoint from __endpoint_ids__/0 first, then wait for any
        # in-flight subscription poll on Bridge.Node to finish while cluster
        # lookups for ep_id still resolve, before deleting ETS and stopping it.
        :ets.insert(@table, {ep_id, %{entry | active: false}})
        refresh_parts_lists()
        drain_node()
        :ets.delete(@table, ep_id)

        case DynamicSupervisor.terminate_child(@endpoints_sup, sup_pid) do
          :ok -> :ok
          {:error, :not_found} -> :ok
        end
    end
  end

  defp drain_node do
    case Process.whereis(Huismus.Matter.Bridge.Node) do
      nil ->
        :ok

      pid when pid == self() ->
        :ok

      pid ->
        try do
          _ = :sys.get_state(pid, 5_000)
          :ok
        catch
          :exit, _reason -> :ok
        end
    end
  end

  defp refresh_parts_lists do
    eps = dynamic_endpoints()
    :ok = update_attribute(:aggregator, :descriptor, :parts_list, eps)
    :ok = update_attribute(:root, :descriptor, :parts_list, [1 | eps])
  end

  defp static_cluster_specs(ep_id, clusters) do
    cluster_ids = Enum.map(clusters, & &1.cluster_id())

    for mod <- clusters do
      name = :"#{__MODULE__}.ep#{ep_id}.#{mod.cluster_name()}"

      opts =
        [
          name: name,
          endpoint: ep_id,
          event_store: @event_store,
          reporting: @reporting
        ] ++ static_cluster_opts(ep_id, mod, cluster_ids)

      %{id: name, start: {mod, :start_link, [opts]}}
    end
  end

  defp static_cluster_opts(0, MatterEx.Cluster.Descriptor, cluster_ids) do
    [
      device_type_list: [device_type(@root_device_type, 2)],
      server_list: cluster_ids,
      parts_list: [1]
    ]
  end

  defp static_cluster_opts(1, MatterEx.Cluster.Descriptor, cluster_ids) do
    [
      device_type_list: [device_type(@aggregator_device_type, 1)],
      server_list: cluster_ids,
      parts_list: []
    ]
  end

  defp static_cluster_opts(0, MatterEx.Cluster.BasicInformation, _cluster_ids) do
    [
      vendor_id: 0xFFF1,
      vendor_name: "Test Vendor",
      product_id: 0x8000,
      product_name: "Huismus",
      node_label: "Huismus"
    ]
  end

  defp static_cluster_opts(_ep_id, _mod, _cluster_ids), do: []

  defp dynamic_cluster_opts(MatterEx.Cluster.Descriptor, device_types, cluster_ids) do
    [
      device_type_list: device_types,
      server_list: cluster_ids,
      parts_list: []
    ]
  end

  defp dynamic_cluster_opts(_mod, _device_types, _cluster_ids), do: []

  defp device_type(id, revision), do: %{0 => {:uint, id}, 1 => {:uint, revision}}

  defp via(ep_id, cluster_name),
    do: {:via, Registry, {@cluster_registry, {ep_id, cluster_name}}}

  defp lookup(ep_id) do
    if :ets.whereis(@table) == :undefined do
      nil
    else
      case :ets.lookup(@table, ep_id) do
        [{^ep_id, entry}] -> entry
        [] -> nil
      end
    end
  end

  defp resolve_endpoint(ep_ref) do
    case __endpoint_id__(ep_ref) do
      nil -> {:error, :unsupported_endpoint}
      ep -> {:ok, ep}
    end
  end

  defp resolve_process(ep, cluster_name) do
    case __process_name__(ep, cluster_name) do
      nil -> {:error, :unsupported_cluster}
      name -> {:ok, name}
    end
  end
end
