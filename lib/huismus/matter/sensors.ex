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
    # After a crash Home still has the devices as the last process left them.
    Home.disconnected(entry())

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
      # What the messages so far of a report in several gave, by its exchange.
      partial: {nil, %{}},
      # Messages of ours without an acknowledgement or answer yet, by their
      # counter: %{exchange_id, frame, attempt, acked, from}. `from` waits for
      # the answer to a command; it is nil for our answer to a report.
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

        sent =
          Channel.send_request(
            state.channel,
            exchange_id,
            :interaction_model,
            :invoke_request,
            request
          )

        {:noreply, sent(state, sent, exchange_id, from)}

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
        {:skip, channel} -> %{state | channel: channel}
        false -> state
      end

    Channel.receive_once(state.channel)
    {:noreply, state}
  end

  def handle_info({:retry, counter}, state) do
    case state.pending[counter] do
      %{acked: false, attempt: attempt} = pending ->
        if attempt < Channel.attempts() do
          Channel.resend(state.channel, pending.frame)
          retry(counter, state.channel)
          {:noreply, put_in(state.pending[counter].attempt, attempt + 1)}
        else
          {:noreply, finish(state, counter, {:error, :unavailable})}
        end

      _acked_or_done ->
        {:noreply, state}
    end
  end

  def handle_info({:no_answer, counter}, state),
    do: {:noreply, finish(state, counter, {:error, :unavailable})}

  def handle_info({:quiet, id}, %{quiet_timer: {id, _timer}} = state) do
    Logger.warning("Matter device went quiet, connecting again")
    Channel.close(state.channel)
    Home.disconnected(entry())
    state = Enum.reduce(Map.keys(state.pending), state, &finish(&2, &1, {:error, :unavailable}))
    {:noreply, connect(%{state | channel: nil, partial: {nil, %{}}})}
  end

  # A frame from a closed socket, or a timer that was replaced.
  def handle_info(_message, state), do: {:noreply, state}

  defp take(state, %{opcode: :standalone_ack}), do: state

  # A message the device starts: a subscription report.
  defp take(state, %{initiator: true, exchange_id: id} = message) do
    earlier = with {^id, values} <- state.partial, do: values, else: (_ -> %{})

    case Interaction.report(message, earlier) do
      {:ok, report} -> state |> answer(message, report.answer) |> take_report(id, report)
      {:error, _reason} -> answer(state, message, nil)
    end
  end

  # The answer to a command of ours, unless it comes after we gave up.
  defp take(state, %{exchange_id: id} = message) do
    state = %{state | channel: Channel.acknowledge(state.channel, id)}

    case Enum.find(state.pending, fn {_, sent} -> sent.from && sent.exchange_id == id end) do
      {counter, _sent} ->
        result = with {:ok, _fields} <- Interaction.invoke_result(message), do: :ok
        finish(state, counter, result)

      nil ->
        state
    end
  end

  defp answer(state, message, nil),
    do: %{state | channel: Channel.acknowledge(state.channel, message.exchange_id, false)}

  defp answer(state, message, payload) do
    sent = Channel.respond(state.channel, message, :interaction_model, :status_response, payload)
    sent(state, sent, message.exchange_id, nil)
  end

  defp take_report(state, id, %{subscription_id: subscription} = report)
       when subscription == state.subscription_id do
    # A list can go on in the next message, so half a report says nothing yet.
    if report.more?,
      do: watch(%{state | partial: {id, report.values}}),
      else: %{state | partial: {nil, %{}}} |> put_values(report.values) |> watch()
  end

  defp take_report(state, _id, _old_subscription), do: state

  defp sent(state, {channel, frame, counter}, exchange_id, from) do
    retry(counter, channel)
    sent = %{exchange_id: exchange_id, frame: frame, attempt: 1, acked: false, from: from}
    %{state | channel: channel, pending: Map.put(state.pending, counter, sent)}
  end

  defp acked(state, counter) do
    case state.pending[counter] do
      nil ->
        state

      # The device has our answer to its report, and that is all.
      %{from: nil} ->
        finish(state, counter, :ok)

      # The device has our command and now has its own time to answer.
      %{acked: false} ->
        Process.send_after(self(), {:no_answer, counter}, Channel.response_timeout())
        put_in(state.pending[counter].acked, true)

      %{acked: true} ->
        state
    end
  end

  defp retry(counter, channel),
    do: Process.send_after(self(), {:retry, counter}, Channel.ack_timeout(channel))

  defp finish(state, counter, reply) do
    {sent, rest} = Map.pop(state.pending, counter)
    if sent && sent.from, do: GenServer.reply(sent.from, reply)
    %{state | pending: rest}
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
        Home.disconnected(entry())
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

  defp entry, do: Huismus.Matter.manifest().id
end
