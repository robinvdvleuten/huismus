defmodule Huismus.Matter.Sensors do
  @moduledoc """
  Keeps a subscription to one commissioned node, such as an Aqara hub with
  the sensors, smoke alarms and curtains behind it, and announces and
  reports them to `Huismus.Home`.

  Commands to those devices go over the same session, each on an exchange of
  its own. This process owns the socket and takes every frame: an answer
  goes to the command waiting on its exchange, a message the device starts
  is a subscription report.

  When the node stays quiet for longer than the subscription allows, for
  example after a restart, it is marked unavailable and connected again.
  """
  use GenServer

  require Logger

  alias Huismus.Home
  alias Huismus.Matter.{CASE, Channel, Device, Discovery, Fabric, Interaction}

  @min_interval 1
  @max_interval 60
  # How long past the promised interval to wait before connecting again.
  @grace_ms 30_000
  @first_retry_ms 1_000
  @max_retry_ms 60_000

  @doc """
  Starts the subscription to the device `fabric` paired. It finds the
  device's address with mDNS on every connect, so it follows a new address.
  """
  def start_link(fabric), do: GenServer.start_link(__MODULE__, fabric, name: __MODULE__)

  @doc """
  Sets `key` of the device `uid` to `value`. Returns `:ok`,
  `{:error, :not_settable}`, `{:error, :unavailable}` when the device does
  not answer, or `{:error, {:status, status}}` when it refuses.
  """
  def command(uid, key, value) do
    case GenServer.whereis(__MODULE__) do
      nil -> {:error, :unavailable}
      # Five attempts of a second each, then the device's answer.
      pid -> GenServer.call(pid, {:command, uid, key, value}, Channel.response_timeout() + 10_000)
    end
  end

  @impl true
  def init(fabric) do
    state = %{
      fabric: fabric,
      channel: nil,
      subscription_id: nil,
      node_uid: Base.encode16(Fabric.compressed_id(fabric)) <> "-#{fabric.device.node_id}",
      values: %{},
      announced: %{},
      max_interval: @max_interval,
      quiet_timer: nil,
      retry_ms: @first_retry_ms,
      # exchange id => %{from, frame, counter, attempt, acked}
      pending: %{}
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_call({:command, _uid, _key, _value}, _from, %{channel: nil} = state),
    do: {:reply, {:error, :unavailable}, state}

  def handle_call({:command, uid, key, value}, from, state) do
    case Device.command(state.values, state.node_uid, uid, key, value) do
      {endpoint, cluster, command, fields} ->
        exchange_id = Channel.new_exchange_id()
        request = Interaction.invoke_request(endpoint, cluster, command, fields)

        {channel, frame, counter} =
          Channel.send_request(
            state.channel,
            exchange_id,
            :interaction_model,
            :invoke_request,
            request
          )

        pending = %{from: from, frame: frame, counter: counter, attempt: 1, acked: false}
        retry(exchange_id, pending, channel)

        {:noreply,
         %{state | channel: channel, pending: Map.put(state.pending, exchange_id, pending)}}

      error ->
        {:reply, error, state}
    end
  end

  @impl true
  def handle_info(:connect, state), do: {:noreply, connect(state)}

  def handle_info({:udp, socket, address, port, data}, %{channel: %{socket: socket}} = state) do
    state =
      with true <- {address, port} == state.channel.peer,
           {:ok, channel, message} <- Channel.receive_frame(state.channel, data) do
        %{state | channel: channel} |> acked(message.ack_counter) |> take(message)
      else
        _ -> state
      end

    Channel.receive_once(state.channel)
    {:noreply, state}
  end

  def handle_info({:retry, exchange_id, attempt}, state) do
    case state.pending[exchange_id] do
      %{acked: false, attempt: ^attempt} = pending ->
        :ok = Channel.resend(state.channel, pending.frame)
        pending = %{pending | attempt: attempt + 1}
        retry(exchange_id, pending, state.channel)
        {:noreply, put_in(state.pending[exchange_id], pending)}

      _acked_or_done ->
        {:noreply, state}
    end
  end

  def handle_info({:no_answer, exchange_id}, state),
    do: {:noreply, finish(state, exchange_id, {:error, :unavailable})}

  def handle_info({:quiet, id}, %{quiet_timer: {id, _timer}} = state) do
    Logger.warning("Matter device went quiet, connecting again")
    Channel.close(state.channel)
    unavailable(state)
    state = Enum.reduce(Map.keys(state.pending), state, &finish(&2, &1, {:error, :unavailable}))
    {:noreply, connect(%{state | channel: nil})}
  end

  # A frame from a closed socket, or a timer that was replaced.
  def handle_info(_message, state), do: {:noreply, state}

  # The answer to a command of ours.
  defp take(state, %{opcode: opcode, initiator: false, exchange_id: id} = message)
       when opcode != :standalone_ack and is_map_key(state.pending, id) do
    state = %{state | channel: Channel.acknowledge(state.channel, id)}
    finish(state, id, with({:ok, _fields} <- Interaction.invoke_result(message), do: :ok))
  end

  # A message the device starts: a subscription report.
  defp take(state, %{initiator: true} = message) do
    case Interaction.report(state.channel, message) do
      {:ok, channel, subscription_id, values} when subscription_id == state.subscription_id ->
        %{state | channel: channel} |> put_values(values) |> watch()

      {:ok, channel, _old_subscription, _values} ->
        %{state | channel: channel}

      {:error, _reason} ->
        %{state | channel: Channel.acknowledge(state.channel, message.exchange_id, false)}
    end
  end

  defp take(state, _ack_or_stray), do: state

  # The device has our command and now has its own time to answer.
  defp acked(state, nil), do: state

  defp acked(state, counter) do
    case Enum.find(state.pending, fn {_id, pending} -> pending.counter == counter end) do
      {id, %{acked: false} = pending} ->
        Process.send_after(self(), {:no_answer, id}, Channel.response_timeout())
        put_in(state.pending[id], %{pending | acked: true})

      _ ->
        state
    end
  end

  defp retry(exchange_id, pending, channel) do
    case Channel.ack_timeout(channel, pending.attempt) do
      :give_up -> send(self(), {:no_answer, exchange_id})
      timeout -> Process.send_after(self(), {:retry, exchange_id, pending.attempt}, timeout)
    end
  end

  defp finish(state, exchange_id, reply) do
    case Map.pop(state.pending, exchange_id) do
      {nil, _pending} ->
        state

      {pending, rest} ->
        GenServer.reply(pending.from, reply)
        %{state | pending: rest}
    end
  end

  defp connect(state) do
    fabric = state.fabric
    node_id = fabric.device.node_id

    with {:ok, address, port} <- Discovery.operational(fabric, node_id),
         {:ok, channel} <- CASE.establish(address, port, fabric, node_id),
         {:ok, channel, values, subscription} <-
           subscribe_or_close(channel) do
      Logger.info("subscribed to Matter node #{node_id}")
      Channel.receive_once(channel)

      %{
        state
        | channel: channel,
          subscription_id: subscription.subscription_id,
          max_interval: subscription.max_interval,
          retry_ms: @first_retry_ms
      }
      |> put_values(values)
      |> available()
      |> watch()
    else
      {:error, reason} ->
        Logger.warning("could not subscribe to Matter device: #{inspect(reason)}")
        unavailable(state)
        Process.send_after(self(), :connect, state.retry_ms)
        %{state | retry_ms: min(state.retry_ms * 2, @max_retry_ms)}
    end
  end

  defp subscribe_or_close(channel) do
    case Interaction.subscribe(channel, Device.paths(), @min_interval, @max_interval) do
      {:ok, _channel, _values, _subscription} = ok ->
        ok

      error ->
        Channel.close(channel)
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

  defp put_values(state, values) when values == %{}, do: state

  defp put_values(state, values) do
    all = Map.merge(state.values, values)
    devices = Device.devices(all, state.node_uid, Map.keys(values))

    announced =
      Map.new(devices, fn device ->
        description = Map.take(device, [:uid, :name, :via, :capabilities])

        if state.announced[device.uid] != description,
          do: Home.announce(entry(), description)

        {device.uid, description}
      end)

    if Map.keys(announced) != Map.keys(state.announced),
      do: Home.synced(entry(), Map.keys(announced))

    for device <- devices do
      if device.values != %{}, do: Home.report(entry(), device.uid, device.values)
      if is_boolean(device.reachable), do: Home.available(entry(), device.uid, device.reachable)
    end

    %{state | values: all, announced: announced}
  end

  # Only the node: the core counts the devices behind it unavailable with it.
  defp available(state) do
    Home.available(entry(), Device.node_uid(state.values, state.node_uid), true)
    state
  end

  defp unavailable(state) do
    if state.announced != %{},
      do: Home.available(entry(), Device.node_uid(state.values, state.node_uid), false)

    state
  end

  defp entry, do: Huismus.Matter.manifest().id
end
