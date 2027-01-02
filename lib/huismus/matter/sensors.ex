defmodule Huismus.Matter.Sensors do
  @moduledoc """
  Keeps a subscription to one commissioned node, such as an Aqara hub with
  the sensors, smoke alarms and curtains behind it, and announces and
  reports them to `Huismus.Home`.

  One `Sensors` process runs per commissioned node, registered in
  `Huismus.Matter.Registry` by `{entry, node_id}`. Transport reliability (MRP)
  and exchange demultiplexing live in `Huismus.Matter.Session`: commands
  invoke directly on that session from the caller's process, while
  peer-initiated subscription reports arrive here as
  `{:matter_message, session, message}`.

  When the node stays quiet for longer than the subscription allows, for
  example after a restart, it is marked unavailable and connected again.
  """
  use GenServer

  require Logger

  alias Huismus.{Home, Matter}
  alias Huismus.Matter.{CASE, Device, Discovery, Fabric, Interaction, Session}

  @min_interval 1
  @max_interval 300
  # How long past the promised interval to wait before connecting again.
  @grace_ms 60_000
  @first_retry_ms 5_000
  @max_retry_ms 60_000

  @doc "Registry via-tuple for the subscription of `node_id` under `entry`."
  def via(entry, node_id),
    do: {:via, Registry, {Huismus.Matter.Registry, {entry, node_id}, %{node_uid: nil, uids: []}}}

  @doc "Looks up the subscription PID for `node_id` under `entry`."
  def whereis(entry, node_id) do
    case Registry.lookup(Huismus.Matter.Registry, {entry, node_id}) do
      [{pid, _meta}] -> pid
      [] -> nil
    end
  end

  @doc "Returns the non-blocking registry metadata `{pid, %{node_uid, uids}}` for `node_id`."
  def lookup(entry, node_id) do
    case Registry.lookup(Huismus.Matter.Registry, {entry, node_id}) do
      [{pid, meta}] -> {pid, meta}
      [] -> nil
    end
  end

  @doc "Finds the subscription PID under `entry` that owns device `uid`, or `nil`."
  def find_by_uid(entry, uid) do
    Registry.select(Huismus.Matter.Registry, [
      {{{entry, :_}, :"$1", :"$2"}, [], [{{:"$1", :"$2"}}]}
    ])
    |> Enum.find_value(fn {pid, %{uids: uids}} -> if uid in uids, do: pid end)
  end

  def child_spec(opts) do
    entry = Keyword.get(opts, :entry, Matter.default_entry())
    %{node_id: node_id} = Keyword.fetch!(opts, :node)

    %{
      id: {__MODULE__, entry, node_id},
      start: {__MODULE__, :start_link, [opts]},
      restart: :permanent
    }
  end

  @doc """
  Starts the subscription to one commissioned node. Accepts `:fabric`, `:node`,
  optional `:entry` (default `"matter"`), optional `:home` (default `Huismus.Home`),
  and optional `:name` (defaults to `via(entry, node.node_id)`).
  """
  def start_link(opts) do
    entry = Keyword.get(opts, :entry, Matter.default_entry())
    %{node_id: node_id} = Keyword.fetch!(opts, :node)
    name = Keyword.get(opts, :name, via(entry, node_id))
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Sets `key` of the device `uid` to `value` on the node managed by `server`.
  Returns `:ok`, `{:error, :not_settable}`, `{:error, :unavailable}` when the
  device does not answer, or `{:error, {:status, status}}` when it refuses.
  """
  def command(server, uid, key, value) do
    case GenServer.call(server, {:prepare_command, uid, key, value}) do
      {:ok, session, action} ->
        result =
          case action do
            {:invoke, endpoint, cluster, command, fields} ->
              Interaction.invoke(session, endpoint, cluster, command, fields)

            {:write, endpoint, cluster, attribute, typed_value} ->
              Interaction.write(session, endpoint, cluster, attribute, typed_value)
          end

        case result do
          :ok -> :ok
          {:ok, _fields} -> :ok
          {:error, reason} when reason in [:timeout, :closed] -> {:error, :unavailable}
          {:error, reason} -> {:error, reason}
        end

      error ->
        error
    end
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @impl true
  def init(opts) do
    # Trap exits so terminate/2 sends CloseSession on supervisor shutdown/unpair,
    # and so unexpected Session exits reconnect with backoff instead of tight-looping.
    Process.flag(:trap_exit, true)

    fabric = Keyword.fetch!(opts, :fabric)
    node = Keyword.fetch!(opts, :node)
    entry = Keyword.get(opts, :entry, Matter.default_entry())
    home = Keyword.get(opts, :home, Home)
    fallback_uid = Fabric.fallback_uid(fabric, node.node_id)

    state = %{
      fabric: fabric,
      node: node,
      entry: entry,
      home: home,
      session: nil,
      connector: nil,
      connect_ref: nil,
      subscription_id: nil,
      node_uid: fallback_uid,
      values: %{},
      announced: %{},
      subscribed_clusters: MapSet.new(),
      max_interval: @max_interval,
      quiet_timer: nil,
      connect_timer: nil,
      retry_ms: @first_retry_ms,
      # What the messages so far of a report in several gave, by its exchange.
      partial: {nil, %{}, []}
    }

    # After a crash Home still has this node's devices as the last process left them.
    update_registry(state, fallback_uid, [])
    Matter.update_node_status(entry, node.node_id, %{status: :connecting, last_error: nil})
    mark_unavailable(state)

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_call({:prepare_command, _uid, _key, _value}, _from, %{session: nil} = state),
    do: {:reply, {:error, :unavailable}, state}

  def handle_call({:prepare_command, uid, key, value}, _from, state) do
    case Device.command(state.values, state.node_uid, uid, key, value) do
      {:invoke, _endpoint, _cluster, _command, _fields} = action ->
        {:reply, {:ok, state.session, action}, state}

      {:write, _endpoint, _cluster, _attribute, _typed_value} = action ->
        {:reply, {:ok, state.session, action}, state}

      error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_info(:connect, %{session: session} = state) when not is_nil(session),
    do: {:noreply, %{state | connect_timer: nil}}

  def handle_info(:connect, %{connector: connector} = state) when not is_nil(connector),
    do: {:noreply, %{state | connect_timer: nil}}

  def handle_info(:connect, state), do: {:noreply, connect(%{state | connect_timer: nil})}

  def handle_info(
        {:connect_ok, ref, session, peer, values, subscription, subscribed_clusters},
        %{connect_ref: ref} = state
      ) do
    Process.link(session)
    :ok = Session.set_handler(session, self())
    now = DateTime.utc_now()
    node_id = state.node.node_id

    Logger.info("subscribed to Matter node #{node_id}")

    Matter.update_node_status(state.entry, node_id, %{
      status: :connected,
      connected_at: now,
      last_report_at: now,
      last_error: nil,
      peer: peer
    })

    Matter.record_event(
      state.entry,
      :info,
      {:node, node_id},
      "Subscribed (max interval #{subscription.max_interval} s)",
      peer
    )

    state =
      %{
        state
        | connector: nil,
          connect_ref: nil,
          session: session,
          subscription_id: subscription.subscription_id,
          subscribed_clusters: subscribed_clusters,
          max_interval: subscription.max_interval,
          retry_ms: @first_retry_ms
      }
      |> put_values(values, false)
      |> available()
      |> watch()

    {:noreply, state}
  end

  def handle_info(
        {:connect_ok, _stale, session, _peer, _values, _subscription, _clusters},
        state
      ) do
    Session.close(session)
    {:noreply, state}
  end

  def handle_info({:connect_error, ref, reason, peer}, %{connect_ref: ref} = state) do
    {:noreply, connect_failed(%{state | connector: nil, connect_ref: nil}, reason, peer)}
  end

  def handle_info({:matter_message, session, message}, %{session: session} = state) do
    {:noreply, take_message(state, message)}
  end

  def handle_info({:matter_session_closed, session}, %{session: session} = state) do
    Logger.warning("Matter peer closed session, reconnecting")

    Matter.record_event(
      state.entry,
      :warning,
      {:node, state.node.node_id},
      "Peer closed session, reconnecting"
    )

    {:noreply, disconnect_and_retry(state, :session_closed)}
  end

  def handle_info({:EXIT, connector, :normal}, %{connector: connector} = state),
    do: {:noreply, %{state | connector: nil}}

  def handle_info({:EXIT, connector, reason}, %{connector: connector} = state) do
    {:noreply, connect_failed(%{state | connector: nil, connect_ref: nil}, reason, nil)}
  end

  def handle_info({:EXIT, session, reason}, %{session: session} = state) do
    Logger.warning("Matter session exited (#{inspect(reason)}), reconnecting")

    Matter.record_event(
      state.entry,
      :warning,
      {:node, state.node.node_id},
      "Session ended (#{inspect(reason)}), reconnecting"
    )

    {:noreply, disconnect_and_retry(state, :session_closed)}
  end

  def handle_info({:static_values, session, values}, %{session: session} = state) do
    state = put_values(state, values, false)
    discovered = Device.supported_clusters(state.values)

    if MapSet.size(state.subscribed_clusters) > 0 and
         not MapSet.subset?(discovered, state.subscribed_clusters) do
      Logger.info(
        "Matter node #{state.node.node_id} added new clusters #{inspect(MapSet.to_list(MapSet.difference(discovered, state.subscribed_clusters)))}, resubscribing"
      )

      state = cancel_quiet_timer(state)
      {:noreply, connect(%{state | partial: {nil, %{}, []}})}
    else
      {:noreply, state}
    end
  end

  def handle_info({:quiet, id}, %{quiet_timer: {id, _timer}} = state) do
    Logger.warning("Matter device went quiet, connecting again")

    Matter.record_event(
      state.entry,
      :warning,
      {:node, state.node.node_id},
      "Device went quiet, reconnecting"
    )

    Matter.update_node_status(state.entry, state.node.node_id, %{
      status: :unreachable,
      last_error: :quiet
    })

    if state.session, do: Session.close(state.session)
    mark_unavailable(state)
    {:noreply, connect(%{state | session: nil, quiet_timer: nil, partial: {nil, %{}, []}})}
  end

  # A message from a closed session, or a timer that was replaced.
  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    if state.connector, do: Process.exit(state.connector, :shutdown)
    if state.session, do: Session.close(state.session)
    :ok
  end

  defp take_message(state, %{exchange_id: id} = message) do
    {earlier_values, earlier_events} =
      with {^id, values, events} <- state.partial, do: {values, events}, else: (_ -> {%{}, []})

    case Interaction.report(message, earlier_values, earlier_events) do
      {:ok, %{subscription_id: subscription} = report}
      when subscription == state.subscription_id ->
        answer(state.session, message, report.answer)
        take_report(state, id, report)

      {:ok, _stale_subscription} ->
        # Tell the peer to cancel this stale subscription instead of acknowledging
        # it with SUCCESS (Matter IM spec §10.6.4).
        Session.respond(
          state.session,
          message,
          :interaction_model,
          :status_response,
          Interaction.invalid_subscription(),
          needs_ack: false
        )

        state

      {:error, reason} ->
        Matter.record_event(
          state.entry,
          :warning,
          {:node, state.node.node_id},
          "Subscription report error: #{Matter.format_reason(reason)}"
        )

        answer(state.session, message, nil)
        state
    end
  end

  defp answer(session, message, nil),
    do: Session.acknowledge(session, message.exchange_id, false)

  defp answer(session, message, payload),
    do: Session.respond(session, message, :interaction_model, :status_response, payload)

  defp take_report(state, id, report) do
    # A list can go on in the next message, so half a report says nothing yet.
    if report.more? do
      watch(%{state | partial: {id, report.values, report.events}})
    else
      Matter.update_node_status(state.entry, state.node.node_id, %{
        last_report_at: DateTime.utc_now()
      })

      state =
        %{state | partial: {nil, %{}, []}}
        |> put_values(report.values, true)
        |> report_events(report.events)
        |> watch()

      state
    end
  end

  defp report_events(state, []), do: state

  defp report_events(state, raw_events) do
    for {uid, values} <- Device.events(state.values, state.node_uid, raw_events) do
      Home.report(state.entry, uid, values, DateTime.utc_now(), state.home)
    end

    state
  end

  # Runs discovery, CASE, initial read, and subscribe in a linked worker so
  # Sensors stays responsive to commands and supervisor shutdowns while connecting.
  defp connect(state) do
    if state.session, do: Session.close(state.session)
    state = cancel_connect_timer(%{state | session: nil})
    parent = self()
    fabric = state.fabric
    node_id = state.node.node_id
    entry = state.entry

    ref = make_ref()

    connector =
      spawn_link(fn ->
        case open_subscription(fabric, node_id, entry, parent) do
          {:ok, session, peer, values, subscription, subscribed_clusters} ->
            send(
              parent,
              {:connect_ok, ref, session, peer, values, subscription, subscribed_clusters}
            )

          {:error, reason, peer} ->
            send(parent, {:connect_error, ref, reason, peer})
        end
      end)

    %{state | connector: connector, connect_ref: ref}
  end

  defp open_subscription(fabric, node_id, entry, owner) do
    case Discovery.operational(fabric, node_id) do
      {:ok, address, port} ->
        peer = Matter.format_peer(address, port)

        case_opts = [
          link: false,
          owner: owner,
          on_event: fn
            {:busy_retry, CASE, wait_ms, attempt, max} ->
              Matter.record_event(
                entry,
                :warning,
                {:node, node_id},
                "CASE peer busy, retrying in #{wait_ms} ms (#{attempt}/#{max})",
                peer
              )

            _other ->
              :ok
          end
        ]

        with {:ok, session} <- CASE.establish(address, port, fabric, node_id, case_opts),
             {:ok, values, subscription, subscribed_clusters} <- prime_and_subscribe(session) do
          {:ok, session, peer, values, subscription, subscribed_clusters}
        else
          {:error, reason} -> {:error, reason, peer}
        end

      {:error, reason} ->
        {:error, reason, nil}
    end
  end

  defp connect_failed(state, reason, peer) do
    Logger.warning("could not subscribe to Matter device: #{inspect(reason)}")

    Matter.update_node_status(state.entry, state.node.node_id, %{
      status: :unreachable,
      last_error: reason,
      peer: peer
    })

    Matter.record_event(
      state.entry,
      :error,
      {:node, state.node.node_id},
      "Could not subscribe: #{Matter.format_reason(reason)}",
      peer
    )

    mark_unavailable(state)
    schedule_reconnect(state)
  end

  defp disconnect_and_retry(state, reason) do
    state = cancel_quiet_timer(state)

    Matter.update_node_status(state.entry, state.node.node_id, %{
      status: :unreachable,
      last_error: reason
    })

    mark_unavailable(state)
    schedule_reconnect(%{state | session: nil, partial: {nil, %{}, []}})
  end

  defp schedule_reconnect(state) do
    state = cancel_connect_timer(state)
    timer = Process.send_after(self(), :connect, state.retry_ms)
    %{state | connect_timer: timer, retry_ms: min(state.retry_ms * 2, @max_retry_ms)}
  end

  defp cancel_connect_timer(%{connect_timer: nil} = state), do: state

  defp cancel_connect_timer(%{connect_timer: timer} = state) do
    Process.cancel_timer(timer)
    %{state | connect_timer: nil}
  end

  defp cancel_quiet_timer(%{quiet_timer: nil} = state), do: state

  defp cancel_quiet_timer(%{quiet_timer: {_id, timer}} = state) do
    Process.cancel_timer(timer)
    %{state | quiet_timer: nil}
  end

  defp prime_and_subscribe(session) do
    with {:ok, static} <- Interaction.read(session, Device.static_paths()),
         {:ok, dynamic, subscription} <-
           Interaction.subscribe(
             session,
             Device.subscribe_paths(static),
             @min_interval,
             @max_interval,
             Device.event_paths(static)
           ) do
      {:ok, Map.merge(static, dynamic), subscription, Device.supported_clusters(static)}
    else
      error ->
        Session.close(session)
        error
    end
  end

  # The device promised a report at least every max_interval seconds.
  defp watch(state) do
    with {_id, timer} <- state.quiet_timer, do: Process.cancel_timer(timer)
    id = make_ref()
    timer = Process.send_after(self(), {:quiet, id}, state.max_interval * 1_000 + @grace_ms)
    %{state | quiet_timer: {id, timer}}
  end

  defp put_values(state, values, _refresh?) when values == %{}, do: state

  defp put_values(state, values, refresh?) do
    all = Map.merge(state.values, values)
    devices = Device.devices(all, state.node_uid, Map.keys(values))
    node_uid = Device.node_uid(all, state.node_uid)

    # Register owned UIDs before announcing so commands arriving immediately
    # after `{:device_updated, id}` can route to this process.
    update_registry(state, node_uid, Enum.map(devices, & &1.uid))
    Matter.register_node_uid(state.entry, state.node.node_id, node_uid)

    announced =
      Map.new(devices, fn device ->
        description = Map.take(device, [:uid, :name, :via, :capabilities])

        if state.announced[device.uid] != description,
          do: Home.announce(state.entry, description, state.home)

        {device.uid, description}
      end)

    if Map.keys(announced) != Map.keys(state.announced),
      do: Home.synced(state.entry, Map.keys(announced), via: node_uid, home: state.home)

    for device <- devices do
      if device.values != %{},
        do: Home.report(state.entry, device.uid, device.values, DateTime.utc_now(), state.home)

      if is_boolean(device.reachable),
        do: Home.available(state.entry, device.uid, device.reachable, state.home)
    end

    if (refresh? and state.session) && Device.parts_changed?(values, state.values) do
      session = state.session
      parent = self()

      spawn(fn ->
        case Interaction.read(session, Device.static_paths()) do
          {:ok, static} ->
            send(parent, {:static_values, session, static})

          {:error, reason} ->
            Logger.warning(
              "Matter static attribute refresh failed for node #{state.node.node_id}: #{Matter.format_reason(reason)}"
            )
        end
      end)
    end

    %{state | values: all, announced: announced}
  end

  # Only the node: the core counts the devices behind it unavailable with it.
  defp available(state) do
    Home.available(state.entry, current_node_uid(state), true, state.home)
    state
  end

  # Marks this node unavailable (or all entry devices if the node was never
  # announced by this process yet, e.g. immediately after a crash).
  defp mark_unavailable(state) do
    uid = current_node_uid(state)

    if Enum.any?(Home.devices(state.home), &(&1.entry == state.entry and &1.uid == uid)) do
      Home.available(state.entry, uid, false, state.home)
    else
      # After a crash before the node reports its UniqueID again, mark any
      # orphaned root node belonging to this entry that has no live subscription.
      for device <- Home.devices(state.home),
          device.entry == state.entry and device.via == nil,
          not owned_by_other_live_node?(state, device.uid) do
        Home.available(state.entry, device.uid, false, state.home)
      end
    end
  end

  defp owned_by_other_live_node?(state, uid) do
    Registry.select(Huismus.Matter.Registry, [
      {{{state.entry, :"$1"}, :_, :"$2"}, [{:"/=", :"$1", state.node.node_id}], [:"$2"]}
    ])
    |> Enum.any?(fn %{uids: uids} -> uid in uids end)
  end

  defp update_registry(state, node_uid, uids) do
    Registry.update_value(
      Huismus.Matter.Registry,
      {state.entry, state.node.node_id},
      fn _ -> %{node_uid: node_uid, uids: uids} end
    )
  end

  defp current_node_uid(state), do: Device.node_uid(state.values, state.node_uid)
end
