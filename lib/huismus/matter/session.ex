defmodule Huismus.Matter.Session do
  @moduledoc """
  Owns a UDP channel to one Matter peer and runs Matter's Message Reliability
  Protocol (MRP) and exchange demultiplexing in one place.

  Used for PASE/CASE handshakes, commissioning, subscriptions, and commands
  alike: outbound requests wait for acknowledgements and responses with up to
  five MRP transmissions, while peer-initiated exchanges (such as subscription
  reports) are forwarded to the registered handler process.
  """
  use GenServer

  alias Huismus.Matter.Channel

  # Matter allows a message 5 transmissions in all.
  @attempts 5
  # How long a device may take to answer once it acknowledged the request,
  # for slow commands such as generating a key.
  @response_timeout 30_000

  @doc "How many times an unacknowledged message is transmitted in all."
  def attempts, do: @attempts

  @doc "How long a peer may take to answer after acknowledging a request."
  def response_timeout, do: @response_timeout

  @doc """
  Starts a session process to `address` and `port` and runs the `protocol`
  handshake (`MatterEx.PASE` or `Huismus.Matter.CASE`).

  Returns `{:ok, pid}` once the encrypted session is established, or
  `{:error, reason}`. Call `close/1` to close the socket and stop the process.
  """
  def establish(address, port, protocol, handshake, opts \\ []) do
    with {:ok, pid} <- start_link(address, port, opts) do
      {:send, opcode, payload, handshake} = protocol.initiate(handshake)

      case run_handshake(pid, Channel.new_exchange_id(), protocol, handshake, opcode, payload) do
        :ok ->
          {:ok, pid}

        {:error, reason} ->
          close(pid)
          {:error, reason}
      end
    end
  end

  defp start_link(address, port, opts),
    do: GenServer.start_link(__MODULE__, {address, port, opts})

  defp run_handshake(pid, exchange_id, protocol, state, opcode, payload) do
    with {:ok, reply} <- request(pid, exchange_id, :secure_channel, opcode, payload) do
      case protocol.handle(state, reply.opcode, reply.payload) do
        {:send, opcode, payload, state} ->
          run_handshake(pid, exchange_id, protocol, state, opcode, payload)

        {:established, session, _state} ->
          :ok = GenServer.call(pid, {:upgrade, exchange_id, session})

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc """
  Sends a request on `exchange_id` and waits for the peer's reply on that
  exchange, handling MRP retransmissions automatically.
  """
  def request(pid, exchange_id, protocol, opcode, payload) do
    GenServer.call(
      pid,
      {:request, exchange_id, protocol, opcode, payload},
      @attempts * 5_000 + @response_timeout + 5_000
    )
  catch
    :exit, _reason -> {:error, :closed}
  end

  @doc "Sends a response to `message` on its exchange with MRP retransmissions."
  def respond(pid, message, protocol, opcode, payload, opts \\ []),
    do: GenServer.call(pid, {:respond, message, protocol, opcode, payload, opts})

  @doc "Sends a standalone acknowledgement for the last unacknowledged message on `exchange_id`."
  def acknowledge(pid, exchange_id, initiator \\ true),
    do: GenServer.call(pid, {:acknowledge, exchange_id, initiator})

  @doc """
  Registers `handler` to receive peer-initiated messages as
  `{:matter_message, session_pid, message}`. Any messages that arrived before
  registration are delivered immediately in order.
  """
  def set_handler(pid, handler), do: GenServer.call(pid, {:set_handler, handler})

  @doc "Closes the underlying socket and stops the session process."
  def close(pid) do
    if Process.alive?(pid), do: GenServer.stop(pid, :normal)
    :ok
  catch
    :exit, _reason -> :ok
  end

  @impl true
  def init({address, port, opts}) do
    with {:ok, channel} <- Channel.open(address, port, opts) do
      {:ok,
       %{
         channel: channel,
         handler: nil,
         buffered: [],
         # Pending outbound frames awaiting ack or reply, by message counter.
         pending: %{},
         # Latest unacknowledged peer message counter, by exchange id.
         acks: %{}
       }}
    else
      {:error, reason} -> {:stop, reason}
    end
  end

  @impl true
  def handle_call({:request, exchange_id, protocol, opcode, payload}, from, state) do
    {ack, acks} = Map.pop(state.acks, exchange_id)

    sent =
      Channel.send_request(state.channel, exchange_id, protocol, opcode, payload, ack)

    {:noreply, track_sent(%{state | acks: acks}, sent, exchange_id, from)}
  end

  def handle_call({:respond, message, protocol, opcode, payload, opts}, _from, state) do
    {ack, acks} = Map.pop(state.acks, message.exchange_id)
    needs_ack = Keyword.get(opts, :needs_ack, true)

    {channel, _frame, _counter} =
      sent =
      Channel.send_response(state.channel, message, protocol, opcode, payload, ack, needs_ack)

    state =
      if needs_ack,
        do: track_sent(%{state | acks: acks}, sent, message.exchange_id, nil),
        else: %{state | channel: channel, acks: acks}

    {:reply, :ok, state}
  end

  def handle_call({:acknowledge, exchange_id, initiator}, _from, state) do
    case Map.pop(state.acks, exchange_id) do
      {nil, _acks} ->
        {:reply, :ok, state}

      {ack_counter, acks} ->
        channel = Channel.send_ack(state.channel, exchange_id, ack_counter, initiator)
        {:reply, :ok, %{state | channel: channel, acks: acks}}
    end
  end

  def handle_call({:upgrade, exchange_id, session}, _from, state) do
    # The final StatusReport asked for an acknowledgement, still unencrypted.
    channel =
      case Map.get(state.acks, exchange_id) do
        nil -> state.channel
        ack_counter -> Channel.send_ack(state.channel, exchange_id, ack_counter, true)
      end

    channel = Channel.set_session(channel, session)
    {:reply, :ok, %{state | channel: channel, acks: %{}}}
  end

  def handle_call({:set_handler, handler}, _from, state) do
    for message <- Enum.reverse(state.buffered),
        do: send(handler, {:matter_message, self(), message})

    {:reply, :ok, %{state | handler: handler, buffered: []}}
  end

  @impl true
  def handle_info({:udp, socket, address, port, data}, %{channel: %{socket: socket}} = state) do
    state =
      with true <- {address, port} == state.channel.peer,
           {:ok, channel, message} <- Channel.receive_frame(state.channel, data) do
        %{state | channel: channel} |> mark_acked(message.ack_counter) |> dispatch(message)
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
        if attempt < @attempts do
          Channel.resend(state.channel, pending.frame)
          timer = schedule_retry(counter, state.channel)

          {:noreply,
           put_in(state.pending[counter], %{pending | attempt: attempt + 1, retry_timer: timer})}
        else
          {:noreply, finish(state, counter, {:error, :timeout})}
        end

      _acked_or_done ->
        {:noreply, state}
    end
  end

  def handle_info({:no_answer, counter}, state),
    do: {:noreply, finish(state, counter, {:error, :timeout})}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(Map.keys(state.pending), &finish(state, &1, {:error, :closed}))
    channel = Channel.send_close_session(state.channel)
    Channel.close(channel)
    :ok
  end

  defp dispatch(state, %{opcode: :standalone_ack}), do: state

  defp dispatch(state, message) do
    state =
      if message.needs_ack,
        do: put_in(state.acks[message.exchange_id], message.message_counter),
        else: state

    case waiting_exchange(state.pending, message) do
      {counter, _pending} ->
        finish(state, counter, {:ok, message})

      nil when message.initiator ->
        deliver_to_handler(state, message)

      nil ->
        state
    end
  end

  defp waiting_exchange(pending, %{initiator: false, exchange_id: exchange_id}) do
    Enum.find(pending, fn {_counter, entry} ->
      entry.from != nil and entry.exchange_id == exchange_id
    end)
  end

  defp waiting_exchange(_pending, _message), do: nil

  defp deliver_to_handler(%{handler: nil} = state, message),
    do: %{state | buffered: [message | state.buffered]}

  defp deliver_to_handler(%{handler: handler} = state, message) do
    send(handler, {:matter_message, self(), message})
    state
  end

  defp track_sent(state, {channel, frame, counter}, exchange_id, from) do
    entry = %{
      exchange_id: exchange_id,
      frame: frame,
      attempt: 1,
      acked: false,
      from: from,
      retry_timer: schedule_retry(counter, channel),
      response_timer: nil
    }

    %{state | channel: channel, pending: Map.put(state.pending, counter, entry)}
  end

  defp mark_acked(state, nil), do: state

  defp mark_acked(state, counter) do
    case state.pending[counter] do
      nil ->
        state

      # Fire-and-forget response (e.g. StatusResponse to a report) is done once acked.
      %{from: nil} ->
        finish(state, counter, :ok)

      %{acked: false} = pending ->
        cancel_timer(pending.retry_timer)
        response_timer = Process.send_after(self(), {:no_answer, counter}, @response_timeout)

        put_in(state.pending[counter], %{
          pending
          | acked: true,
            retry_timer: nil,
            response_timer: response_timer
        })

      %{acked: true} ->
        state
    end
  end

  defp finish(state, counter, reply) do
    case Map.pop(state.pending, counter) do
      {nil, _pending} ->
        state

      {entry, rest} ->
        cancel_timer(entry.retry_timer)
        cancel_timer(entry.response_timer)
        if entry.from, do: GenServer.reply(entry.from, reply)
        %{state | pending: rest}
    end
  end

  defp schedule_retry(counter, channel),
    do: Process.send_after(self(), {:retry, counter}, channel.attempt_timeout)

  defp cancel_timer(nil), do: :ok
  defp cancel_timer(ref), do: Process.cancel_timer(ref)
end
