defmodule Huismus.Matter.PASE do
  @moduledoc """
  Opens a PASE session to a Matter device whose commissioning window is
  open, with Huismus as the commissioner.

  The passcode from the setup code proves Huismus may commission the device.
  The session that comes out encrypts everything the commissioning needs next.

  The messages before the session are plaintext and go over UDP, so each
  asks for an acknowledgement and is sent again when none comes (MRP).
  """

  import Bitwise

  alias MatterEx.PASE
  alias MatterEx.Protocol.{MessageCodec, ProtocolID}
  alias MatterEx.Protocol.MessageCodec.{Header, ProtoHeader}

  @secure_channel 0x0000
  # Matter allows a message 5 transmissions in all.
  @attempts 5
  @attempt_timeout 1_000

  @doc """
  Opens a PASE session to the device at `address` (an IP tuple) and `port`.

  Returns `{:ok, connection}`, where `connection.session` holds the session
  keys and `connection.socket` the UDP socket, owned by the calling process.
  """
  def establish(address, port, passcode, opts \\ []) do
    family = if tuple_size(address) == 8, do: :inet6, else: :inet
    {:ok, socket} = :gen_udp.open(0, [:binary, family, active: false])

    connection = %{
      socket: socket,
      peer: {address, port},
      # A commissioner without an operational identity yet uses a random
      # node id for the unsecured session.
      node_id: random(64),
      exchange_id: random(16),
      counter: random(28),
      ack: nil,
      attempt_timeout: Keyword.get(opts, :attempt_timeout, @attempt_timeout)
    }

    pase = PASE.new_commissioner(passcode: passcode, local_session_id: random_session_id())
    {:send, opcode, payload, pase} = PASE.initiate(pase)

    case run(connection, pase, opcode, payload) do
      {:ok, connection} ->
        {:ok, connection}

      {:error, reason} ->
        :gen_udp.close(socket)
        {:error, reason}
    end
  end

  defp run(connection, pase, opcode, payload) do
    with {:ok, connection, reply_opcode, reply} <- request(connection, opcode, payload) do
      case PASE.handle(pase, reply_opcode, reply) do
        {:send, opcode, payload, pase} ->
          run(connection, pase, opcode, payload)

        {:established, session, _pase} ->
          connection = send_ack(connection)
          {:ok, Map.put(connection, :session, session)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Sends one message on the exchange and waits for the device's answer.
  defp request(connection, opcode, payload) do
    {frame, connection} =
      frame(connection, opcode, payload, needs_ack: true, ack: connection.ack)

    send_and_receive(connection, frame, 1)
  end

  defp send_and_receive(_connection, _frame, attempt) when attempt > @attempts,
    do: {:error, :timeout}

  defp send_and_receive(connection, frame, attempt) do
    {address, port} = connection.peer
    :ok = :gen_udp.send(connection.socket, address, port, frame)

    case receive_reply(connection) do
      {:ok, message} ->
        {:ok, %{connection | ack: message.header.message_counter},
         ProtocolID.opcode_name(message.proto.protocol_id, message.proto.opcode),
         message.proto.payload}

      :timeout ->
        send_and_receive(connection, frame, attempt + 1)
    end
  end

  # Skips what is not the next message on our exchange: bare acknowledgements,
  # resends of what we already have, and anything from elsewhere.
  defp receive_reply(connection) do
    {address, port} = connection.peer

    case :gen_udp.recv(connection.socket, 0, connection.attempt_timeout) do
      {:ok, {^address, ^port, data}} ->
        with {:ok, message} <- MessageCodec.decode(data),
             true <- reply?(connection, message) do
          {:ok, message}
        else
          _ -> receive_reply(connection)
        end

      {:ok, _from_elsewhere} ->
        receive_reply(connection)

      {:error, :timeout} ->
        :timeout
    end
  end

  defp reply?(connection, %{header: header, proto: proto}) do
    header.session_id == 0 and proto.exchange_id == connection.exchange_id and
      not proto.initiator and header.message_counter != connection.ack and
      ProtocolID.opcode_name(proto.protocol_id, proto.opcode) != :standalone_ack
  end

  # The device asked to acknowledge its last message, the StatusReport.
  defp send_ack(connection) do
    {frame, connection} =
      frame(connection, :standalone_ack, <<>>, needs_ack: false, ack: connection.ack)

    {address, port} = connection.peer
    :ok = :gen_udp.send(connection.socket, address, port, frame)
    connection
  end

  defp frame(connection, opcode, payload, opts) do
    header = %Header{
      session_id: 0,
      message_counter: connection.counter,
      source_node_id: connection.node_id
    }

    proto = %ProtoHeader{
      initiator: true,
      needs_ack: opts[:needs_ack],
      ack_counter: opts[:ack],
      opcode: ProtocolID.opcode(:secure_channel, opcode),
      exchange_id: connection.exchange_id,
      protocol_id: @secure_channel,
      payload: payload
    }

    frame = IO.iodata_to_binary(MessageCodec.encode(header, proto))
    {frame, %{connection | counter: connection.counter + 1}}
  end

  defp random(bits),
    do: :crypto.strong_rand_bytes(8) |> :binary.decode_unsigned() |> band((1 <<< bits) - 1)

  # Session id 0 means "unsecured", so it cannot be ours.
  defp random_session_id, do: :rand.uniform(0xFFFE)
end
