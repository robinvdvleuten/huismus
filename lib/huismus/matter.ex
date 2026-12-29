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
  @max_events 20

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

  @doc "Live in-memory connection statuses for paired nodes on `entry`, keyed by `node_id`."
  def node_statuses(entry \\ @default_entry), do: GenServer.call(via(entry), :node_statuses)

  @doc "Recent in-memory Matter diagnostic events on `entry` (newest first, up to #{@max_events})."
  def events(entry \\ @default_entry), do: GenServer.call(via(entry), :events)

  @doc "Records an in-memory diagnostic event for `entry`."
  def record_event(entry \\ @default_entry, level, scope, message, peer \\ nil)
      when level in [:info, :warning, :error] and is_binary(message) do
    GenServer.cast(via(entry), {:record_event, level, scope, message, peer, DateTime.utc_now()})
  end

  @doc "Updates live in-memory connection status for `node_id` on `entry`."
  def update_node_status(entry \\ @default_entry, node_id, update) when is_map(update) do
    GenServer.cast(via(entry), {:node_status, node_id, update})
  end

  @doc "Formats an IP tuple and port for diagnostic display."
  def format_peer(address, port) do
    ip = address |> :inet.ntoa() |> to_string()
    if tuple_size(address) == 8, do: "[#{ip}]:#{port}", else: "#{ip}:#{port}"
  end

  @doc """
  Pairs a device that is in commissioning mode and shows setup `code`, such
  as a code the Aqara app gives to add a hub to another controller.

  Accepts optional `:on_progress` callback receiving `{:step, phase}`,
  `{:trying_peer, peer, index, total}`, and `{:busy_retry, phase, wait_ms, attempt, max}`.
  """
  def pair(code, entry \\ @default_entry, opts \\ []) do
    fabric = fabric(entry)
    on_progress = Keyword.get(opts, :on_progress, fn _ -> :ok end)

    with {:ok, setup} <- SetupCode.parse(code),
         _ = on_progress.({:step, :discover}),
         found = Discovery.commissionable(setup.short_discriminator),
         _ = record_discovery(entry, setup.short_discriminator, found),
         {:ok, node} <- commission(entry, found, setup.passcode, fabric, on_progress),
         :ok <- keep(entry, fabric, node) do
      record_event(entry, :info, :pairing, "Paired node ##{format_node_id(node.node_id)}")
      :ok
    else
      {:error, :not_found} = error ->
        Logger.warning("pairing failed: #{inspect(error)}")
        error

      {:error, :invalid_setup_code} = error ->
        Logger.warning("pairing failed: #{inspect(error)}")
        error

      error ->
        Logger.warning("pairing failed: #{inspect(error)}")
        error
    end
  end

  # Another device in pairing mode can match the code's short discriminator,
  # such as Huismus's own bridge; only the right one takes the passcode.
  defp commission(entry, found, passcode, fabric, on_progress) do
    total = length(found)

    found
    |> Enum.with_index(1)
    |> Enum.reduce_while({:error, :not_found}, fn {{address, port}, index}, _error ->
      peer = format_peer(address, port)
      on_progress.({:trying_peer, peer, index, total})

      progress = fn
        {:busy_retry, phase, wait_ms, attempt, max} = event ->
          record_event(
            entry,
            :warning,
            :pairing,
            "#{phase_label(phase)} peer busy, retrying in #{wait_ms} ms (#{attempt}/#{max})",
            peer
          )

          on_progress.(event)

        event ->
          on_progress.(event)
      end

      case Commissioner.commission(address, port, passcode, fabric, on_progress: progress) do
        {:error, :confirmation_failed} = error ->
          if index < total do
            record_event(
              entry,
              :info,
              :pairing,
              "Setup code did not match candidate #{index}/#{total}; trying next",
              peer
            )
          else
            record_event(entry, :error, :pairing, "Setup code rejected by device", peer)
          end

          {:cont, error}

        {:error, reason} = error ->
          record_event(entry, :error, :pairing, "Pairing failed: #{format_reason(reason)}", peer)
          {:halt, error}

        result ->
          {:halt, result}
      end
    end)
  end

  defp record_discovery(entry, discriminator, []) do
    record_event(
      entry,
      :warning,
      :pairing,
      "Discovery found no device for short discriminator #{discriminator}"
    )
  end

  defp record_discovery(entry, _discriminator, found) do
    peers = Enum.map_join(found, ", ", fn {addr, port} -> format_peer(addr, port) end)
    record_event(entry, :info, :pairing, "Discovery matched #{peers}")
  end

  defp phase_label(:pase), do: "PASE"
  defp phase_label(:case), do: "CASE"

  defp format_node_id(node_id), do: Integer.to_string(node_id, 16)

  defp format_reason({:status_report, status}), do: "status_report #{inspect(status)}"
  defp format_reason(reason), do: inspect(reason)

  # A device that is not saved would keep a controller that does not know it.
  defp keep(entry, fabric, node) do
    with {:error, reason} = error <- GenServer.call(via(entry), {:paired, node}) do
      record_event(
        entry,
        :error,
        :pairing,
        "Could not save paired node ##{format_node_id(node.node_id)}: #{inspect(reason)}"
      )

      with {:error, undo_reason} <- remove(fabric, node) do
        Logger.warning(
          "the device still has Huismus; remove it in the device's own app: #{inspect(undo_reason)}"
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
         :ok <- remove(fabric, node),
         :ok <- GenServer.call(via(entry), {:unpaired, node_id}) do
      record_event(entry, :info, {:node, node_id}, "Unpaired node")
      :ok
    else
      {:error, reason} = error ->
        record_event(entry, :error, {:node, node_id}, "Unpair failed: #{format_reason(reason)}")
        error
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

      {:ok,
       %{
         entry: entry,
         home: home,
         fabric: fabric,
         node_uids: %{},
         node_statuses: %{},
         events: [],
         event_seq: 0
       }}
    end
  end

  @impl true
  def handle_cast({:node_uid, node_id, uid}, state) do
    state = put_in(state.node_uids[node_id], uid)
    broadcast(state.entry, :matter_status_changed)
    {:noreply, state}
  end

  def handle_cast({:node_status, node_id, update}, state) do
    current =
      Map.get(state.node_statuses, node_id, %{
        status: :connecting,
        connected_at: nil,
        last_report_at: nil,
        last_error: nil,
        peer: nil
      })

    state = put_in(state.node_statuses[node_id], Map.merge(current, update))
    broadcast(state.entry, :matter_status_changed)
    {:noreply, state}
  end

  def handle_cast({:record_event, level, scope, message, peer, at}, state) do
    seq = state.event_seq + 1

    event = %{
      id: seq,
      at: at,
      level: level,
      scope: scope,
      message: message,
      peer: peer
    }

    events = Enum.take([event | state.events], @max_events)
    broadcast(state.entry, :matter_events_changed)
    {:noreply, %{state | events: events, event_seq: seq}}
  end

  @impl true
  def handle_call(:fabric, _from, state), do: {:reply, state.fabric, state}

  def handle_call(:events, _from, state), do: {:reply, state.events, state}

  def handle_call(:node_statuses, _from, state) do
    statuses =
      Map.new(Fabric.nodes(state.fabric), fn %{node_id: node_id} ->
        status =
          Map.get(state.node_statuses, node_id, %{
            status: :connecting,
            connected_at: nil,
            last_report_at: nil,
            last_error: nil,
            peer: nil
          })

        {node_id, Map.put(status, :node_uid, Map.get(state.node_uids, node_id))}
      end)

    {:reply, statuses, state}
  end

  def handle_call({:paired, node}, _from, state) do
    fabric = Fabric.put_node(state.fabric, node)

    case Fabric.save(fabric) do
      :ok ->
        start_sensors(state.entry, state.home, fabric, node)
        broadcast(state.entry, :matter_nodes_changed)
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
        broadcast(state.entry, :matter_nodes_changed)

        {:reply, :ok,
         %{
           state
           | fabric: fabric,
             node_uids: Map.delete(state.node_uids, node_id),
             node_statuses: Map.delete(state.node_statuses, node_id)
         }}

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

  defp broadcast(entry, message),
    do: Phoenix.PubSub.broadcast(Huismus.PubSub, "matter:#{entry}", message)
end
