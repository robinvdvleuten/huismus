defmodule Huismus.Matter do
  @moduledoc """
  Huismus's Matter controller: its fabric, the commissioned nodes it paired,
  and a `Huismus.Matter.Sensors` subscription per node.

  The fabric lives in the database as versioned JSON. Pairing and unpairing
  talk to devices from the caller's process; this process keeps the database
  and the per-node subscriptions in step, so the page stays responsive.
  """
  @behaviour Huismus.Integration

  use GenServer

  require Logger

  alias Huismus.{Home, Integration}
  alias Huismus.Matter.{Commissioner, Discovery, Fabric, Sensors, SetupCode}

  @default_entry "matter"
  @sensors_supervisor Huismus.Matter.SensorsSupervisor

  @doc "Starts the controller, its node registry, and its per-node subscription supervisor."
  @impl Huismus.Integration
  def child_spec(opts) do
    opts = if is_list(opts), do: opts, else: []
    entry = Keyword.get(opts, :entry, @default_entry)

    children = [
      {Registry, keys: :unique, name: Huismus.Matter.Registry},
      {DynamicSupervisor, name: @sensors_supervisor},
      %{id: {:controller, entry}, start: {__MODULE__, :start_link, [opts]}}
    ]

    %{
      id: {__MODULE__, entry},
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }
  end

  def start_link(opts \\ []) do
    opts = if is_list(opts), do: opts, else: []
    entry = Keyword.get(opts, :entry, @default_entry)
    GenServer.start_link(__MODULE__, opts, name: via(entry))
  end

  @doc "Registry via-tuple for the Matter controller of `entry`."
  def via(entry \\ @default_entry), do: Integration.via(__MODULE__, entry)

  @impl Huismus.Integration
  def manifest,
    do: %{id: @default_entry, name: "Matter", contract: 1, kinds: []}

  @impl Huismus.Integration
  def command(entry \\ @default_entry, uid, values)
      when is_map(values) and map_size(values) > 0 do
    case find_sensors(entry, uid) do
      nil ->
        {:error, :unavailable}

      pid ->
        Enum.reduce_while(values, :ok, fn {key, value}, :ok ->
          case Sensors.command(pid, uid, key, value) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)
    end
  end

  @doc "Every paired node on `entry`, as `[%{node_id: id, fabric_index: index}]`."
  def nodes(entry \\ @default_entry), do: entry |> fabric() |> Fabric.nodes()

  @doc """
  Pairs a device that is in commissioning mode and shows setup `code`, such
  as a code the Aqara app gives to add a hub to another controller.
  """
  def pair(code, entry \\ @default_entry) do
    fabric = fabric(entry)

    with {:ok, setup} <- SetupCode.parse(code),
         found = Discovery.commissionable(setup.short_discriminator),
         {:ok, node} <- commission(found, setup.passcode, fabric),
         :ok <- keep(entry, fabric, node) do
      :ok
    else
      error ->
        Logger.warning("pairing failed: #{inspect(error)}")
        error
    end
  end

  # Another device in pairing mode can match the code's short discriminator,
  # such as Huismus's own bridge; only the right one takes the passcode.
  defp commission(found, passcode, fabric) do
    Enum.reduce_while(found, {:error, :not_found}, fn {address, port}, _error ->
      case Commissioner.commission(address, port, passcode, fabric) do
        {:error, :confirmation_failed} = error -> {:cont, error}
        result -> {:halt, result}
      end
    end)
  end

  # A device that is not saved would keep a controller that does not know it.
  defp keep(entry, fabric, node) do
    with {:error, _reason} = error <- GenServer.call(via(entry), {:paired, node}) do
      with {:error, reason} <- remove(fabric, node) do
        Logger.warning(
          "the device still has Huismus; remove it in the device's own app: #{inspect(reason)}"
        )
      end

      error
    end
  end

  defp remove(fabric, node) do
    with {:ok, address, port} <- Discovery.operational(fabric, node.node_id),
         do: Commissioner.remove(address, port, fabric, node)
  end

  @doc "Removes Huismus's fabric from `node_id`, then forgets that node."
  def unpair(node_id, entry \\ @default_entry) do
    fabric = fabric(entry)

    with %{} = node <- Map.get(fabric.nodes, node_id) || {:error, :not_paired},
         :ok <- remove(fabric, node) do
      GenServer.call(via(entry), {:unpaired, node_id})
    end
  end

  @doc """
  Forgets `node_id` without telling it, for a device that is gone or was
  reset; then remove Huismus in the device's own app.
  """
  def forget(node_id, entry \\ @default_entry) do
    fabric = fabric(entry)

    if Map.has_key?(fabric.nodes, node_id),
      do: GenServer.call(via(entry), {:unpaired, node_id}),
      else: {:error, :not_paired}
  end

  @doc "Subscribes to Matter pairing changes (`:matter_nodes_changed`)."
  def subscribe(entry \\ @default_entry),
    do: Phoenix.PubSub.subscribe(Huismus.PubSub, "matter:#{entry}")

  defp fabric(entry), do: GenServer.call(via(entry), :fabric)

  defp find_sensors(entry, uid) do
    Registry.select(Huismus.Matter.Registry, [
      {{{entry, :_}, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}
    ])
    |> Enum.find_value(fn {pid, %{uids: uids}} -> if uid in uids, do: pid end)
  end

  @impl true
  def init(opts) do
    entry = Keyword.get(opts, :entry, @default_entry)
    home = Keyword.get(opts, :home, Home)
    Home.register_entry(entry, __MODULE__, home)

    with {:ok, fabric} <- Fabric.load_or_create() do
      for node <- Fabric.nodes(fabric), do: start_sensors(entry, home, fabric, node)
      {:ok, %{entry: entry, home: home, fabric: fabric, node_uids: %{}}}
    end
  end

  @impl true
  def handle_cast({:node_uid, node_id, uid}, state) do
    {:noreply, put_in(state.node_uids[node_id], uid)}
  end

  @impl true
  def handle_call(:fabric, _from, state), do: {:reply, state.fabric, state}

  def handle_call({:paired, node}, _from, state) do
    fabric = Fabric.put_node(state.fabric, node)

    case Fabric.save(fabric) do
      :ok ->
        start_sensors(state.entry, state.home, fabric, node)
        broadcast(state.entry)
        {:reply, :ok, %{state | fabric: fabric}}

      {:error, reason} ->
        Logger.error("could not save the Matter fabric: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:unpaired, node_id}, _from, state) do
    fabric = Fabric.delete_node(state.fabric, node_id)

    case Fabric.save(fabric) do
      :ok ->
        stop_sensors(state, node_id, fabric)
        broadcast(state.entry)

        {:reply, :ok, %{state | fabric: fabric, node_uids: Map.delete(state.node_uids, node_id)}}

      {:error, reason} ->
        Logger.error("could not save the Matter fabric: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  defp start_sensors(entry, home, fabric, node) do
    DynamicSupervisor.start_child(
      @sensors_supervisor,
      {Sensors, fabric: fabric, node: node, entry: entry, home: home}
    )
  end

  defp stop_sensors(state, node_id, fabric) do
    fallback_uid = Base.encode16(Fabric.compressed_id(state.fabric)) <> "-#{node_id}"

    node_uid =
      case Sensors.lookup(state.entry, node_id) do
        nil ->
          Map.get(state.node_uids, node_id, fallback_uid)

        {pid, %{node_uid: uid}} ->
          DynamicSupervisor.terminate_child(@sensors_supervisor, pid)
          Map.get(state.node_uids, node_id) || uid || fallback_uid
      end

    if fabric.nodes == %{} do
      Home.remove_entry(state.entry, state.home)
    else
      Home.remove_device(state.entry, node_uid, state.home)
    end
  end

  defp broadcast(entry),
    do: Phoenix.PubSub.broadcast(Huismus.PubSub, "matter:#{entry}", :matter_nodes_changed)
end
