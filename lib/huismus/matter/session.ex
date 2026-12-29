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

  require Logger

  alias Huismus.Matter.Channel
  alias MatterEx.Protocol.StatusReport

  # Matter allows a message 5 transmissions in all.
  @attempts 5
  # How long a device may take to answer once it acknowledged the request,
  # for slow commands such as generating a key.
  @response_timeout 30_000
  # Matter Core Spec §4.14.1.2 / §4.14.2.2: a responder may answer PASE/CASE
  # with StatusReport(BUSY) and an optional 16-bit LE wait time in ms.
  @busy_retries 3
  @default_busy_wait_ms 500
  @max_busy_wait_ms 5_000
  @general_busy 2
  @protocol_secure_channel 0x0000
  @protocol_code_busy 0x0004
  @protocol_code_close_session StatusReport.close_session()

  @status_codes %{
    no_shared_trust_roots: 0x0001,
    invalid_parameter: 0x0002,
    close_session: @protocol_code_close_session,
    busy: @protocol_code_busy,
    session_not_found: 0x0005
  }

  @status_names Map.new(@status_codes, fn {name, code} -> {code, name} end)

  @doc "Formats a Secure Channel StatusReport reason for diagnostics."
  def format_status_report(name) when is_atom(name) do
    case Map.get(@status_codes, name) do
      nil ->
        "StatusReport: #{inspect(name)}"

      code ->
        hex = code |> Integer.to_string(16) |> String.pad_leading(4, "0")
        "StatusReport: #{name} (0x#{hex})"
    end
  end

  def format_status_report(other), do: "StatusReport: #{inspect(other)}"

  @doc """
  Starts a session process to `address` and `port` and runs the `protocol`
  handshake (`MatterEx.PASE` or `Huismus.Matter.CASE`).

  Returns `{:ok, pid}` once the encrypted session is established, or
  `{:error, reason}`. Call `close/1` to close the socket and stop the process.
  """
  def establish(address, port, protocol, handshake, opts \\ []) do
    busy_retries = Keyword.get(opts, :busy_retries, @busy_retries)
    max_busy_wait_ms = Keyword.get(opts, :max_busy_wait_ms, @max_busy_wait_ms)
    on_event = Keyword.get(opts, :on_event)

    with {:ok, pid} <- start_link(address, port, opts) do
      case attempt_handshake(
             pid,
             protocol,
             handshake,
             busy_retries,
             busy_retries,
             max_busy_wait_ms,
             on_event
           ) do
        :ok ->
          {:ok, pid}

        {:error, reason} ->
          close(pid)
          {:error, reason}
      end
    end
  end

  defp start_link(address, port, opts) do
    if Keyword.get(opts, :link, true),
      do: GenServer.start_link(__MODULE__, {address, port, opts}),
      else: GenServer.start(__MODULE__, {address, port, opts})
  end

  defp attempt_handshake(
         pid,
         protocol,
         handshake,
         retries_left,
         max_retries,
         max_busy_wait_ms,
         on_event
       ) do
    {:send, opcode, payload, state} = protocol.initiate(handshake)
    exchange_id = Channel.new_exchange_id()

    case run_handshake(pid, exchange_id, protocol, state, opcode, payload) do
      :ok ->
        :ok

      {:busy, wait_ms} when retries_left > 0 ->
        wait_ms = min(wait_ms, max_busy_wait_ms)
        attempt = max_retries - retries_left + 1
        Logger.info("Matter #{inspect(protocol)} peer busy; retrying in #{wait_ms}ms")

        if is_function(on_event, 1),
          do: on_event.({:busy_retry, protocol, wait_ms, attempt, max_retries})

        if wait_ms > 0, do: Process.sleep(wait_ms)

        attempt_handshake(
          pid,
          protocol,
          handshake,
          retries_left - 1,
          max_retries,
          max_busy_wait_ms,
          on_event
        )

      {:busy, _wait_ms} ->
        {:error, {:status_report, :busy}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp run_handshake(pid, exchange_id, protocol, state, opcode, payload) do
    with {:ok, reply} <- request(pid, exchange_id, :secure_channel, opcode, payload) do
      case protocol.handle(state, reply.opcode, reply.payload) do
        {:send, opcode, payload, state} ->
          run_handshake(pid, exchange_id, protocol, state, opcode, payload)

        {:established, session, _state} ->
          :ok = GenServer.call(pid, {:upgrade, exchange_id, session})

        {:error, :unexpected_message} ->
          handle_unexpected_handshake_reply(pid, exchange_id, protocol, state, reply)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp handle_unexpected_handshake_reply(
         pid,
         exchange_id,
         protocol,
         state,
         %{opcode: :status_report, payload: payload}
       ) do
    :ok = acknowledge(pid, exchange_id)

    case decode_status_report(payload) do
      {:busy, wait_ms} ->
        {:busy, wait_ms}

      {:status, status} ->
        Logger.warning(
          "Matter #{inspect(protocol)} failed in #{inspect(state.state)}: status_report #{inspect(status)}"
        )

        {:error, {:status_report, status}}

      :invalid ->
        Logger.warning(
          "Matter #{inspect(protocol)} failed in #{inspect(state.state)}: invalid status_report"
        )

        {:error, :unexpected_message}
    end
  end

  defp handle_unexpected_handshake_reply(pid, exchange_id, protocol, state, reply) do
    :ok = acknowledge(pid, exchange_id)

    Logger.warning(
      "Matter #{inspect(protocol)} unexpected #{inspect(reply.opcode)} in #{inspect(state.state)}"
    )

    {:error, {:unexpected_message, reply.opcode}}
  end

  defp decode_status_report(
         <<@general_busy::unsigned-little-16, @protocol_secure_channel::unsigned-little-32,
           @protocol_code_busy::unsigned-little-16, rest::binary>>
       ) do
    wait_ms =
      case rest do
        <<ms::unsigned-little-16, _::binary>> -> ms
        _ -> @default_busy_wait_ms
      end

    {:busy, wait_ms}
  end

  defp decode_status_report(payload) do
    case StatusReport.decode(payload) do
      {:ok, %StatusReport{protocol_id: @protocol_secure_channel, protocol_code: code} = sr} ->
        {:status, status_name(code) || %{general_code: sr.general_code, protocol_code: code}}

      {:ok, %StatusReport{} = sr} ->
        {:status,
         %{
           general_code: sr.general_code,
           protocol_id: sr.protocol_id,
           protocol_code: sr.protocol_code
         }}

      {:error, _} ->
        :invalid
    end
  end

  defp status_name(code), do: Map.get(@status_names, code)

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
    # Ensure terminate/2 sends CloseSession even when stopped by a supervisor (:shutdown).
    Process.flag(:trap_exit, true)

    with {:ok, channel} <- Channel.open(address, port, opts) do
      owner = Keyword.get(opts, :owner)
      owner_ref = if owner, do: Process.monitor(owner)

      {:ok,
       %{
         channel: channel,
         handler: nil,
         handler_ref: owner_ref,
         buffered: [],
         peer_closed: false,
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
    if state.handler_ref, do: Process.demonitor(state.handler_ref, [:flush])
    ref = Process.monitor(handler)

    for message <- Enum.reverse(state.buffered),
        do: send(handler, {:matter_message, self(), message})

    {:reply, :ok, %{state | handler: handler, handler_ref: ref, buffered: []}}
  end

  @impl true
  def handle_info({:udp, socket, address, port, data}, %{channel: %{socket: socket}} = state) do
    result =
      with true <- {address, port} == state.channel.peer,
           {:ok, channel, message} <- Channel.receive_frame(state.channel, data) do
        %{state | channel: channel} |> mark_acked(message.ack_counter) |> dispatch(message)
      else
        {:skip, channel} -> {:continue, %{state | channel: channel}}
        false -> {:continue, state}
      end

    case result do
      {:continue, state} ->
        Channel.receive_once(state.channel)
        {:noreply, state}

      {:peer_closed, state} ->
        {:stop, :normal, %{state | peer_closed: true}}
    end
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

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{handler_ref: ref} = state),
    do: {:stop, :normal, %{state | handler: nil, handler_ref: nil}}

  def handle_info({:EXIT, _pid, :normal}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(Map.keys(state.pending), &finish(state, &1, {:error, :closed}))

    channel =
      if state.peer_closed,
        do: state.channel,
        else: Channel.send_close_session(state.channel)

    Channel.close(channel)
    :ok
  end

  defp dispatch(state, %{opcode: :standalone_ack}), do: {:continue, state}

  defp dispatch(state, message) do
    if state.channel.session != nil and peer_close_session?(message) do
      channel =
        if message.needs_ack do
          Channel.send_ack(
            state.channel,
            message.exchange_id,
            message.message_counter,
            not message.initiator
          )
        else
          state.channel
        end

      if state.handler, do: send(state.handler, {:matter_session_closed, self()})
      {:peer_closed, %{state | channel: channel}}
    else
      {:continue, dispatch_message(state, message)}
    end
  end

  defp dispatch_message(state, message) do
    case waiting_exchange(state.pending, message) do
      {counter, _pending} ->
        state = record_ack(state, message)
        finish(state, counter, {:ok, message})

      nil when message.initiator ->
        state = record_ack(state, message)
        deliver_to_handler(state, message)

      # Late or unsolicited response: acknowledge immediately if asked so the
      # peer stops retransmitting, without leaking an entry in state.acks.
      nil ->
        if message.needs_ack do
          channel =
            Channel.send_ack(state.channel, message.exchange_id, message.message_counter, true)

          %{state | channel: channel}
        else
          state
        end
    end
  end

  defp record_ack(state, %{needs_ack: true} = message),
    do: put_in(state.acks[message.exchange_id], message.message_counter)

  defp record_ack(state, _message), do: state

  defp peer_close_session?(%{opcode: :status_report, payload: payload}) do
    case StatusReport.decode(payload) do
      {:ok,
       %StatusReport{
         protocol_id: @protocol_secure_channel,
         protocol_code: @protocol_code_close_session
       }} ->
        true

      _ ->
        false
    end
  end

  defp peer_close_session?(_message), do: false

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
