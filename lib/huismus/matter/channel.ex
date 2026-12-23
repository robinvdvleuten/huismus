defmodule Huismus.Matter.Channel do
  @moduledoc """
  Messages to one Matter device over UDP, with the reliability Matter adds on
  top (MRP): every request asks for an acknowledgement and is sent again when
  none comes.

  Without a session the messages are plaintext, as PASE needs. Once a session
  is set, they are encrypted with its keys.
  """

  import Bitwise

  alias MatterEx.Protocol.{MessageCodec, ProtocolID}
  alias MatterEx.Protocol.MessageCodec.{Header, ProtoHeader}
  alias MatterEx.SecureChannel

  defstruct [
    :socket,
    :peer,
    :node_id,
    :counter,
    :session,
    :last_received,
    :attempt_timeout,
    ack: nil
  ]

  # Matter allows a message 5 transmissions in all.
  @attempts 5
  # How long a device may take to answer once it acknowledged the request,
  # for slow commands such as generating a key.
  @response_timeout 30_000

  @doc """
  Opens a channel to the device at `address` (an IP tuple) and `port`, and
  runs the session handshake of `protocol`, `MatterEx.PASE` or
  `Huismus.Matter.CASE`, from its first state.

  Returns `{:ok, channel}` with the session set. The channel's socket belongs
  to the calling process; `close/1` closes it.
  """
  def establish(address, port, protocol, handshake, opts \\ []) do
    with {:ok, channel} <- open(address, port, opts) do
      {:send, opcode, payload, handshake} = protocol.initiate(handshake)

      case handshake(channel, new_exchange_id(), protocol, handshake, opcode, payload) do
        {:ok, channel} ->
          {:ok, channel}

        {:error, reason} ->
          close(channel)
          {:error, reason}
      end
    end
  end

  defp handshake(channel, exchange_id, protocol, state, opcode, payload) do
    with {:ok, channel, reply} <- request(channel, exchange_id, :secure_channel, opcode, payload) do
      case protocol.handle(state, reply.opcode, reply.payload) do
        {:send, opcode, payload, state} ->
          handshake(channel, exchange_id, protocol, state, opcode, payload)

        {:established, session, _state} ->
          # The StatusReport asked for an acknowledgement, still unencrypted.
          channel = acknowledge(channel, exchange_id)
          {:ok, %{channel | session: session, ack: nil, last_received: nil}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp open(address, port, opts) do
    family = if tuple_size(address) == 8, do: :inet6, else: :inet

    with {:ok, socket} <- :gen_udp.open(0, [:binary, family, active: false]) do
      {:ok,
       %__MODULE__{
         socket: socket,
         peer: {address, port},
         # Without an operational identity yet, the unsecured session uses
         # a random node id.
         node_id: random(64),
         counter: random(28),
         attempt_timeout: Keyword.get(opts, :attempt_timeout, 1_000)
       }}
    end
  end

  def close(%__MODULE__{socket: socket}), do: :gen_udp.close(socket)

  def new_exchange_id, do: random(16)

  # Session id 0 means "unsecured", so it cannot be ours.
  def new_session_id, do: :rand.uniform(0xFFFE)

  @doc """
  Sends `payload` as `opcode` of `protocol` (`:secure_channel` or
  `:interaction_model`) and waits for the device's answer on that exchange.

  Returns `{:ok, channel, message}`, where `message` has `:opcode`,
  `:payload`, `:exchange_id` and `:initiator`.
  """
  def request(%__MODULE__{} = channel, exchange_id, protocol, opcode, payload) do
    # The request carries the acknowledgement of the device's last message,
    # which was on this exchange.
    {frame, counter, channel} =
      seal_request(%{channel | ack: nil}, exchange_id, protocol, opcode, payload, channel.ack)

    send_and_receive(channel, frame, counter, exchange_id, 1)
  end

  @doc """
  Sends a request on a new exchange without waiting, for a socket in active
  mode whose owner takes the answer from `receive_frame/2`. Returns
  `{channel, frame, counter}`: resend `frame` with `resend/2` until a message
  acknowledges `counter`, as `ack_timeout/2` says.
  """
  def send_request(%__MODULE__{} = channel, exchange_id, protocol, opcode, payload) do
    {frame, counter, channel} = seal_request(channel, exchange_id, protocol, opcode, payload, nil)
    :ok = send_frame(channel, frame)
    {channel, frame, counter}
  end

  def resend(%__MODULE__{} = channel, frame), do: send_frame(channel, frame)

  @doc """
  How long to wait for an acknowledgement after `attempt` transmissions of
  a request, or `:give_up`.
  """
  def ack_timeout(%__MODULE__{}, attempt) when attempt >= @attempts, do: :give_up
  def ack_timeout(%__MODULE__{attempt_timeout: timeout}, _attempt), do: timeout

  @doc "How long a device may take to answer a request it acknowledged."
  def response_timeout, do: @response_timeout

  defp seal_request(channel, exchange_id, protocol, opcode, payload, ack) do
    proto = %ProtoHeader{
      initiator: true,
      needs_ack: true,
      ack_counter: ack,
      opcode: ProtocolID.opcode(protocol, opcode),
      exchange_id: exchange_id,
      protocol_id: ProtocolID.protocol_id(protocol),
      payload: payload
    }

    seal(channel, proto)
  end

  @doc """
  Answers `message` on its exchange without waiting for anything back, for
  exchanges that end with our answer, such as a subscription report.
  """
  def respond(%__MODULE__{} = channel, message, protocol, opcode, payload) do
    proto = %ProtoHeader{
      initiator: not message.initiator,
      needs_ack: true,
      ack_counter: channel.ack,
      opcode: ProtocolID.opcode(protocol, opcode),
      exchange_id: message.exchange_id,
      protocol_id: ProtocolID.protocol_id(protocol),
      payload: payload
    }

    {frame, _counter, channel} = seal(%{channel | ack: nil}, proto)
    :ok = send_frame(channel, frame)
    channel
  end

  @doc """
  Takes a frame that arrived outside `request/5`, for a socket in active mode.
  Returns `{:ok, channel, message}`, where `message` also has the
  `:ack_counter` it acknowledges, if any; a bare acknowledgement has opcode
  `:standalone_ack`. Returns `:skip` for resends and frames that do not
  decrypt.
  """
  def receive_frame(%__MODULE__{} = channel, data) do
    with {:ok, channel, frame} <- open_frame(channel, data) do
      {:ok, channel, message} = take(channel, frame)
      {:ok, channel, Map.put(message, :ack_counter, frame.proto.ack_counter)}
    end
  end

  @doc "Lets the next frame arrive as a `{:udp, ...}` message to the owner."
  def receive_once(%__MODULE__{socket: socket}), do: :inet.setopts(socket, active: :once)

  @doc "Acknowledges the device's last message on `exchange_id`, when it asked for that."
  def acknowledge(channel, exchange_id, initiator \\ true)

  def acknowledge(%__MODULE__{ack: nil} = channel, _exchange_id, _initiator), do: channel

  def acknowledge(%__MODULE__{} = channel, exchange_id, initiator) do
    proto = %ProtoHeader{
      initiator: initiator,
      ack_counter: channel.ack,
      opcode: ProtocolID.opcode(:secure_channel, :standalone_ack),
      exchange_id: exchange_id,
      protocol_id: ProtocolID.protocol_id(:secure_channel)
    }

    {frame, _counter, channel} = seal(channel, proto)
    :ok = send_frame(channel, frame)
    %{channel | ack: nil}
  end

  defp send_and_receive(_channel, _frame, _counter, _exchange_id, attempt)
       when attempt > @attempts,
       do: {:error, :timeout}

  defp send_and_receive(channel, frame, counter, exchange_id, attempt) do
    :ok = send_frame(channel, frame)

    case receive_reply(channel, counter, exchange_id, channel.attempt_timeout) do
      {:ok, channel, message} -> {:ok, channel, message}
      :timeout -> send_and_receive(channel, frame, counter, exchange_id, attempt + 1)
      {:error, reason} -> {:error, reason}
    end
  end

  defp receive_reply(channel, counter, exchange_id, timeout) do
    {address, port} = channel.peer

    case :gen_udp.recv(channel.socket, 0, timeout) do
      {:ok, {^address, ^port, data}} ->
        case open_frame(channel, data) do
          {:ok, channel, %{proto: %{exchange_id: ^exchange_id, initiator: false}} = message} ->
            reply(channel, message, counter, exchange_id)

          _not_ours ->
            receive_reply(channel, counter, exchange_id, timeout)
        end

      {:ok, _from_elsewhere} ->
        receive_reply(channel, counter, exchange_id, timeout)

      {:error, :timeout} ->
        :timeout

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp reply(channel, %{proto: proto} = frame, counter, exchange_id) do
    cond do
      opcode(proto) == :standalone_ack and proto.ack_counter == counter ->
        receive_reply(channel, counter, exchange_id, @response_timeout)

      opcode(proto) == :standalone_ack ->
        receive_reply(channel, counter, exchange_id, channel.attempt_timeout)

      true ->
        take(channel, frame)
    end
  end

  defp take(channel, %{header: header, proto: proto}) do
    ack = if proto.needs_ack, do: header.message_counter

    {:ok, %{channel | ack: ack, last_received: header.message_counter},
     %{
       opcode: opcode(proto),
       payload: proto.payload,
       exchange_id: proto.exchange_id,
       initiator: proto.initiator
     }}
  end

  defp opcode(proto), do: ProtocolID.opcode_name(proto.protocol_id, proto.opcode)

  defp send_frame(channel, frame) do
    {address, port} = channel.peer
    :gen_udp.send(channel.socket, address, port, frame)
  end

  defp seal(%__MODULE__{session: nil} = channel, proto) do
    header = %Header{
      session_id: 0,
      message_counter: channel.counter,
      source_node_id: channel.node_id
    }

    frame = IO.iodata_to_binary(MessageCodec.encode(header, proto))
    {frame, channel.counter, %{channel | counter: channel.counter + 1}}
  end

  defp seal(%__MODULE__{session: session} = channel, proto) do
    {frame, session, counter} = SecureChannel.seal_with_counter(session, proto)
    {frame, counter, %{channel | session: session}}
  end

  # Drops resends of the message we just took, which unsecured sessions
  # cannot tell apart otherwise; SecureChannel.open/2 refuses them itself.
  defp open_frame(%__MODULE__{session: nil} = channel, data) do
    case MessageCodec.decode(data) do
      {:ok, %{header: %{session_id: 0, message_counter: counter}} = message}
      when counter != channel.last_received ->
        {:ok, channel, message}

      _ ->
        :skip
    end
  end

  defp open_frame(%__MODULE__{session: session} = channel, data) do
    case SecureChannel.open(session, data) do
      {:ok, message, session} -> {:ok, %{channel | session: session}, message}
      {:error, _reason} -> :skip
    end
  end

  defp random(bits),
    do: :crypto.strong_rand_bytes(8) |> :binary.decode_unsigned() |> band((1 <<< bits) - 1)
end
