defmodule Huismus.Matter.Channel do
  @moduledoc """
  Low-level UDP frame encoding, encryption, and duplicate-acknowledgement for
  one Matter peer.

  Without a session, frames are plaintext (as PASE and CASE handshakes need).
  Once a session is set, frames are encrypted with its keys. Per Matter Core
  Spec §4.4.1.1 / §4.4.1.4, unicast encrypted messages omit `source_node_id`
  (`S` flag = 0) while still binding the AES-CCM nonce to `local_node_id`.
  Reliability (MRP retries, timeouts, and exchange demultiplexing) lives in
  `Huismus.Matter.Session`.
  """

  import Bitwise

  alias MatterEx.Protocol.{Counter, MessageCodec, ProtocolID, StatusReport}
  alias MatterEx.Protocol.MessageCodec.{Header, ProtoHeader}
  alias MatterEx.SecureChannel

  require Logger

  # Keeps the session's keys out of logs and crash reports.
  @derive {Inspect, except: [:session]}
  defstruct [
    :socket,
    :peer,
    :node_id,
    :counter,
    :session,
    :attempt_timeout,
    seen_unsecured: MapSet.new()
  ]

  @doc "Opens a UDP socket to `address` and `port` in `active: :once` mode."
  def open(address, port, opts \\ []) do
    family = if tuple_size(address) == 8, do: :inet6, else: :inet

    with {:ok, socket} <- :gen_udp.open(0, [:binary, family, active: :once]) do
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

  @doc "Switches the channel to an established encrypted session."
  def set_session(%__MODULE__{} = channel, session),
    do: %{channel | session: session, seen_unsecured: MapSet.new()}

  def new_exchange_id, do: random(16)

  # Session id 0 means "unsecured", so it cannot be ours.
  def new_session_id, do: :rand.uniform(0xFFFE)

  @doc "Lets the next frame arrive as a `{:udp, ...}` message to the owner."
  def receive_once(%__MODULE__{socket: socket}), do: :inet.setopts(socket, active: :once)

  @doc "Seals and sends an initiator request on `exchange_id`."
  def send_request(%__MODULE__{} = channel, exchange_id, protocol, opcode, payload, ack \\ nil) do
    proto = %ProtoHeader{
      initiator: true,
      needs_ack: true,
      ack_counter: ack,
      opcode: ProtocolID.opcode(protocol, opcode),
      exchange_id: exchange_id,
      protocol_id: ProtocolID.protocol_id(protocol),
      payload: payload
    }

    {frame, counter, channel} = seal(channel, proto)
    send_frame(channel, frame)
    {channel, frame, counter}
  end

  @doc "Seals and sends a response to `message` on its exchange."
  def send_response(
        %__MODULE__{} = channel,
        message,
        protocol,
        opcode,
        payload,
        ack \\ nil,
        needs_ack \\ true
      ) do
    proto = %ProtoHeader{
      initiator: not message.initiator,
      needs_ack: needs_ack,
      ack_counter: ack,
      opcode: ProtocolID.opcode(protocol, opcode),
      exchange_id: message.exchange_id,
      protocol_id: ProtocolID.protocol_id(protocol),
      payload: payload
    }

    {frame, counter, channel} = seal(channel, proto)
    send_frame(channel, frame)
    {channel, frame, counter}
  end

  @doc "Sends a standalone acknowledgement for `ack_counter` on `exchange_id`."
  def send_ack(%__MODULE__{} = channel, exchange_id, ack_counter, initiator \\ true) do
    proto = %ProtoHeader{
      initiator: initiator,
      ack_counter: ack_counter,
      opcode: ProtocolID.opcode(:secure_channel, :standalone_ack),
      exchange_id: exchange_id,
      protocol_id: ProtocolID.protocol_id(:secure_channel)
    }

    {frame, _counter, channel} = seal(channel, proto)
    send_frame(channel, frame)
    channel
  end

  @doc """
  Sends an unreliable Secure Channel `CloseSession` StatusReport (Matter Core
  Spec §4.14.2.7) so the peer immediately frees its CASE/PASE session slot.
  Does nothing if no encrypted session is established yet.
  """
  def send_close_session(%__MODULE__{session: nil} = channel), do: channel

  def send_close_session(%__MODULE__{} = channel) do
    payload =
      StatusReport.encode(%StatusReport{
        general_code: StatusReport.general_success(),
        protocol_id: ProtocolID.protocol_id(:secure_channel),
        protocol_code: StatusReport.close_session()
      })

    proto = %ProtoHeader{
      initiator: true,
      needs_ack: false,
      opcode: ProtocolID.opcode(:secure_channel, :status_report),
      exchange_id: new_exchange_id(),
      protocol_id: ProtocolID.protocol_id(:secure_channel),
      payload: payload
    }

    {frame, _counter, channel} = seal(channel, proto)
    send_frame(channel, frame)
    channel
  end

  @doc "Resends an already-sealed frame."
  def resend(%__MODULE__{} = channel, frame), do: send_frame(channel, frame)

  @doc """
  Decodes and decrypts an inbound UDP payload.

  Returns `{:ok, channel, message}` with `:opcode`, `:payload`, `:exchange_id`,
  `:initiator`, `:needs_ack`, `:message_counter`, and `:ack_counter`.
  Returns `{:skip, channel}` for duplicates (which it re-acknowledges) and
  frames that do not decrypt.
  """
  def receive_frame(%__MODULE__{} = channel, data) do
    case open_frame(channel, data) do
      {:ok, channel, %{header: header, proto: proto}} ->
        {:ok, channel,
         %{
           opcode: opcode(proto),
           payload: proto.payload,
           exchange_id: proto.exchange_id,
           initiator: proto.initiator,
           needs_ack: proto.needs_ack,
           message_counter: header.message_counter,
           ack_counter: proto.ack_counter
         }}

      {:skip, channel} ->
        {:skip, channel}
    end
  end

  defp opcode(proto), do: ProtocolID.opcode_name(proto.protocol_id, proto.opcode)

  # A frame the network does not take, such as while it is down, is one more
  # that got lost: resending it is what MRP is for.
  defp send_frame(channel, frame) do
    {address, port} = channel.peer

    with {:error, reason} <- :gen_udp.send(channel.socket, address, port, frame),
         do: Logger.warning("could not send to the Matter device: #{inspect(reason)}")

    :ok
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

  # Matter Core Spec §4.4.1.1 / §4.4.1.4: unicast encrypted sessions MUST omit
  # source_node_id (S flag = 0), while the AES-CCM nonce still uses local_node_id.
  defp seal(%__MODULE__{session: session} = channel, proto) do
    {counter_val, new_counter} = Counter.next(session.counter)

    header = %Header{
      session_id: session.peer_session_id,
      message_counter: counter_val,
      source_node_id: nil,
      privacy: false,
      session_type: :unicast
    }

    nonce = MessageCodec.build_nonce(0, counter_val, session.local_node_id)

    frame =
      IO.iodata_to_binary(
        MessageCodec.encode_encrypted(header, proto, session.encrypt_key, nonce)
      )

    {frame, counter_val, %{channel | session: %{session | counter: new_counter}}}
  end

  # Drops resends of unsecured messages already seen during the handshake so
  # standalone ACKs cannot evict an earlier handshake message from deduplication.
  defp open_frame(%__MODULE__{session: nil} = channel, data) do
    case MessageCodec.decode(data) do
      {:ok, %{header: %{session_id: 0, message_counter: counter}, proto: proto} = message} ->
        if MapSet.member?(channel.seen_unsecured, counter) do
          channel =
            if proto.needs_ack,
              do: send_ack(channel, proto.exchange_id, counter, not proto.initiator),
              else: channel

          {:skip, channel}
        else
          {:ok, %{channel | seen_unsecured: MapSet.put(channel.seen_unsecured, counter)}, message}
        end

      {:ok, %{header: %{session_id: sid}}} ->
        Logger.debug("Matter unsecured channel ignored packet for session_id=#{sid}")
        {:skip, channel}

      {:error, reason} ->
        Logger.debug("Matter unsecured channel failed to decode packet: #{inspect(reason)}")
        {:skip, channel}
    end
  end

  defp open_frame(%__MODULE__{session: session} = channel, data) do
    case SecureChannel.open(session, data) do
      {:ok, message, session} ->
        {:ok, %{channel | session: mask_counter_windows(session)}, message}

      {:error, :duplicate} ->
        {:skip, acknowledge_again(channel, data)}

      {:error, reason} ->
        Logger.debug("Matter encrypted channel skipped frame: #{inspect(reason)}")
        {:skip, channel}
    end
  end

  # MatterEx.Protocol.Counter shifts its replay bitmap without masking to 32 bits,
  # which would otherwise grow an arbitrary-precision bignum on long-lived sessions.
  defp mask_counter_windows(%{counter: %{peer_windows: windows} = counter} = session) do
    masked =
      Map.new(windows, fn {peer, {max, bitmap}} -> {peer, {max, band(bitmap, 0xFFFFFFFF)}} end)

    %{session | counter: %{counter | peer_windows: masked}}
  end

  # The device sends a message again when our acknowledgement got lost.
  defp acknowledge_again(channel, data) do
    # Without the counters it has seen, the session opens the message once more.
    {:ok, %{header: header, proto: proto}, _session} =
      SecureChannel.open(%{channel.session | counter: Counter.new()}, data)

    if proto.needs_ack do
      send_ack(channel, proto.exchange_id, header.message_counter, not proto.initiator)
    else
      channel
    end
  end

  defp random(bits),
    do: :crypto.strong_rand_bytes(8) |> :binary.decode_unsigned() |> band((1 <<< bits) - 1)
end
