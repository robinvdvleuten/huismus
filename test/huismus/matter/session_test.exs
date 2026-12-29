defmodule Huismus.Matter.SessionTest do
  use ExUnit.Case, async: true

  alias Huismus.Matter.{CASE, Channel, Fabric, PASE, Session}
  alias MatterEx.Protocol.{MessageCodec, ProtocolID, StatusReport}
  alias MatterEx.Protocol.MessageCodec.{Header, ProtoHeader}

  @passcode 20_202_021
  @salt :crypto.strong_rand_bytes(16)

  test "retries PASE on StatusReport(BUSY) and succeeds on a fresh exchange" do
    {:ok, peer} = :gen_udp.open(0, [:binary, :inet, active: false])
    {:ok, port} = :inet.port(peer)

    device =
      MatterEx.PASE.new_device(
        passcode: @passcode,
        salt: @salt,
        iterations: 1000,
        local_session_id: 42
      )

    task =
      Task.async(fn ->
        # First attempt: reply BUSY with a 10ms wait time.
        {:ok, {addr, from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h1, proto: p1}} = MessageCodec.decode(data)
        assert ProtocolID.opcode_name(p1.protocol_id, p1.opcode) == :pbkdf_param_request

        busy_payload =
          <<2::unsigned-little-16, 0::unsigned-little-32, 4::unsigned-little-16,
            10::unsigned-little-16>>

        send_unsecured(
          peer,
          addr,
          from_port,
          1,
          p1.exchange_id,
          :status_report,
          busy_payload,
          h1.message_counter
        )

        # Expect standalone ACK for the StatusReport, then a fresh PBKDFParamRequest on a new exchange.
        {:ok, {^addr, ^from_port, ack_data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{proto: ack_proto}} = MessageCodec.decode(ack_data)
        assert ProtocolID.opcode_name(ack_proto.protocol_id, ack_proto.opcode) == :standalone_ack

        {:ok, {^addr, ^from_port, retry_data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h2, proto: p2}} = MessageCodec.decode(retry_data)
        assert ProtocolID.opcode_name(p2.protocol_id, p2.opcode) == :pbkdf_param_request
        refute p2.exchange_id == p1.exchange_id

        complete_pase(peer, addr, from_port, device, h2, p2, 2)
      end)

    assert {:ok, session} = PASE.establish({127, 0, 0, 1}, port, @passcode, attempt_timeout: 500)
    assert :ok = Task.await(task, 5_000)
    Session.close(session)
    :gen_udp.close(peer)
  end

  test "returns decoded status_report error instead of unexpected_message" do
    {:ok, peer} = :gen_udp.open(0, [:binary, :inet, active: false])
    {:ok, port} = :inet.port(peer)

    task =
      Task.async(fn ->
        {:ok, {addr, from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h, proto: p}} = MessageCodec.decode(data)

        sr =
          StatusReport.encode(%StatusReport{
            general_code: StatusReport.general_failure(),
            protocol_id: ProtocolID.protocol_id(:secure_channel),
            protocol_code: StatusReport.invalid_parameter()
          })

        send_unsecured(
          peer,
          addr,
          from_port,
          1,
          p.exchange_id,
          :status_report,
          sr,
          h.message_counter
        )
      end)

    assert {:error, {:status_report, :invalid_parameter}} =
             PASE.establish({127, 0, 0, 1}, port, @passcode, attempt_timeout: 500)

    Task.await(task, 5_000)
    :gen_udp.close(peer)
  end

  test "unsecured duplicate filtering ignores retransmissions even after a standalone_ack" do
    {:ok, peer} = :gen_udp.open(0, [:binary, :inet, active: false])
    {:ok, port} = :inet.port(peer)
    {:ok, channel} = Channel.open({127, 0, 0, 1}, port)

    msg_frame = encode_unsecured(500, 77, :pbkdf_param_response, <<1, 2, 3>>, true)
    ack_frame = encode_unsecured(501, 77, :standalone_ack, <<>>, false)

    assert {:ok, channel, %{opcode: :pbkdf_param_response}} =
             Channel.receive_frame(channel, msg_frame)

    assert {:ok, channel, %{opcode: :standalone_ack}} =
             Channel.receive_frame(channel, ack_frame)

    # Retransmission of counter 500 after standalone_ack 501 must still be skipped.
    assert {:skip, _channel} = Channel.receive_frame(channel, msg_frame)

    Channel.close(channel)
    :gen_udp.close(peer)
  end

  test "retries CASE on StatusReport(BUSY) and completes on a fresh exchange" do
    {:ok, peer} = :gen_udp.open(0, [:binary, :inet, active: false])
    {:ok, port} = :inet.port(peer)

    fabric = Fabric.new()
    node_id = Fabric.new_node_id()
    {device_pub, device_priv} = :crypto.generate_key(:ecdh, :prime256v1)

    device =
      MatterEx.CASE.new_device(
        noc: Fabric.issue_noc(fabric, device_pub, node_id),
        private_key: device_priv,
        ipk: Fabric.operational_ipk(fabric),
        root_public_key: fabric.root_public_key,
        node_id: node_id,
        fabric_id: fabric.fabric_id,
        local_session_id: 99
      )

    task =
      Task.async(fn ->
        {:ok, {addr, from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h1, proto: p1}} = MessageCodec.decode(data)
        assert ProtocolID.opcode_name(p1.protocol_id, p1.opcode) == :case_sigma1

        busy_payload =
          <<2::unsigned-little-16, 0::unsigned-little-32, 4::unsigned-little-16,
            10::unsigned-little-16>>

        send_unsecured(
          peer,
          addr,
          from_port,
          1,
          p1.exchange_id,
          :status_report,
          busy_payload,
          h1.message_counter
        )

        # Standalone ACK for BUSY, then Sigma1 on a new exchange.
        {:ok, {^addr, ^from_port, ack_data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{proto: ack_proto}} = MessageCodec.decode(ack_data)
        assert ProtocolID.opcode_name(ack_proto.protocol_id, ack_proto.opcode) == :standalone_ack

        {:ok, {^addr, ^from_port, retry_data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h2, proto: p2}} = MessageCodec.decode(retry_data)
        assert ProtocolID.opcode_name(p2.protocol_id, p2.opcode) == :case_sigma1
        refute p2.exchange_id == p1.exchange_id

        complete_case(peer, addr, from_port, device, h2, p2, 2)
      end)

    assert {:ok, session} =
             CASE.establish({127, 0, 0, 1}, port, fabric, node_id, attempt_timeout: 500)

    assert :ok = Task.await(task, 5_000)
    Session.close(session)
    :gen_udp.close(peer)
  end

  test "returns no_shared_trust_roots when CASE peer rejects Sigma1" do
    {:ok, peer} = :gen_udp.open(0, [:binary, :inet, active: false])
    {:ok, port} = :inet.port(peer)

    fabric = Fabric.new()
    node_id = Fabric.new_node_id()

    task =
      Task.async(fn ->
        {:ok, {addr, from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h, proto: p}} = MessageCodec.decode(data)

        sr =
          StatusReport.encode(%StatusReport{
            general_code: StatusReport.general_failure(),
            protocol_id: ProtocolID.protocol_id(:secure_channel),
            protocol_code: StatusReport.no_shared_trust_roots()
          })

        send_unsecured(
          peer,
          addr,
          from_port,
          1,
          p.exchange_id,
          :status_report,
          sr,
          h.message_counter
        )
      end)

    assert {:error, {:status_report, :no_shared_trust_roots}} =
             CASE.establish({127, 0, 0, 1}, port, fabric, node_id, attempt_timeout: 500)

    Task.await(task, 5_000)
    :gen_udp.close(peer)
  end

  test "completes PASE when peer sends standalone_ack and retransmits an earlier frame" do
    {:ok, peer} = :gen_udp.open(0, [:binary, :inet, active: false])
    {:ok, port} = :inet.port(peer)

    device =
      MatterEx.PASE.new_device(
        passcode: @passcode,
        salt: @salt,
        iterations: 1000,
        local_session_id: 43
      )

    task =
      Task.async(fn ->
        # Drop first PBKDFParamRequest so MRP retransmits it.
        {:ok, {_addr, _from_port, _dropped}} = :gen_udp.recv(peer, 0, 5_000)

        # Answer the retransmission with PBKDFParamResponse.
        {:ok, {addr, from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h1, proto: p1}} = MessageCodec.decode(data)

        {:reply, :pbkdf_param_response, pbkdf_resp, device} =
          MatterEx.PASE.handle(device, :pbkdf_param_request, p1.payload)

        pbkdf_frame =
          encode_unsecured(
            10,
            p1.exchange_id,
            :pbkdf_param_response,
            pbkdf_resp,
            true,
            h1.message_counter
          )

        :ok = :gen_udp.send(peer, addr, from_port, pbkdf_frame)

        # Receive Pake1; send standalone_ack first, then a stale resend of PBKDFParamResponse,
        # then the real Pake2.
        {:ok, {^addr, ^from_port, pake1_data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h2, proto: p2}} = MessageCodec.decode(pake1_data)

        ack_frame =
          encode_unsecured(11, p2.exchange_id, :standalone_ack, <<>>, false, h2.message_counter)

        :ok = :gen_udp.send(peer, addr, from_port, ack_frame)
        :ok = :gen_udp.send(peer, addr, from_port, pbkdf_frame)

        {:reply, :pase_pake2, pake2_resp, device} =
          MatterEx.PASE.handle(device, :pase_pake1, p2.payload)

        send_unsecured(
          peer,
          addr,
          from_port,
          12,
          p2.exchange_id,
          :pase_pake2,
          pake2_resp,
          h2.message_counter
        )

        # Receive Pake3 (skipping the standalone ACK sent for the duplicate pbkdf_frame).
        {h3, p3} = recv_non_ack(peer, addr, from_port)

        {:established, :status_report, sr_payload, _session, _device} =
          MatterEx.PASE.handle(device, :pase_pake3, p3.payload)

        send_unsecured(
          peer,
          addr,
          from_port,
          13,
          p3.exchange_id,
          :status_report,
          sr_payload,
          h3.message_counter
        )

        :ok
      end)

    assert {:ok, session} = PASE.establish({127, 0, 0, 1}, port, @passcode, attempt_timeout: 50)
    assert :ok = Task.await(task, 5_000)
    Session.close(session)
    :gen_udp.close(peer)
  end

  defp recv_non_ack(peer, addr, from_port) do
    {:ok, {^addr, ^from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
    {:ok, %{header: h, proto: p}} = MessageCodec.decode(data)

    if ProtocolID.opcode_name(p.protocol_id, p.opcode) == :standalone_ack,
      do: recv_non_ack(peer, addr, from_port),
      else: {h, p}
  end

  defp complete_case(peer, addr, from_port, device, h, p, counter) do
    {:reply, opcode, payload, device} =
      MatterEx.CASE.handle(device, ProtocolID.opcode_name(p.protocol_id, p.opcode), p.payload)

    send_unsecured(
      peer,
      addr,
      from_port,
      counter,
      p.exchange_id,
      opcode,
      payload,
      h.message_counter
    )

    {:ok, {^addr, ^from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
    {:ok, %{header: h, proto: p}} = MessageCodec.decode(data)

    {:established, opcode, payload, _session, _device} =
      MatterEx.CASE.handle(device, ProtocolID.opcode_name(p.protocol_id, p.opcode), p.payload)

    send_unsecured(
      peer,
      addr,
      from_port,
      counter + 1,
      p.exchange_id,
      opcode,
      payload,
      h.message_counter
    )

    :ok
  end

  defp complete_pase(peer, addr, from_port, device, h, p, counter) do
    {:reply, opcode, payload, device} =
      MatterEx.PASE.handle(device, ProtocolID.opcode_name(p.protocol_id, p.opcode), p.payload)

    send_unsecured(
      peer,
      addr,
      from_port,
      counter,
      p.exchange_id,
      opcode,
      payload,
      h.message_counter
    )

    {:ok, {^addr, ^from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
    {:ok, %{header: h, proto: p}} = MessageCodec.decode(data)

    case MatterEx.PASE.handle(device, ProtocolID.opcode_name(p.protocol_id, p.opcode), p.payload) do
      {:reply, opcode, payload, device} ->
        send_unsecured(
          peer,
          addr,
          from_port,
          counter + 1,
          p.exchange_id,
          opcode,
          payload,
          h.message_counter
        )

        {:ok, {^addr, ^from_port, data}} = :gen_udp.recv(peer, 0, 5_000)
        {:ok, %{header: h, proto: p}} = MessageCodec.decode(data)

        {:established, opcode, payload, _session, _device} =
          MatterEx.PASE.handle(device, ProtocolID.opcode_name(p.protocol_id, p.opcode), p.payload)

        send_unsecured(
          peer,
          addr,
          from_port,
          counter + 2,
          p.exchange_id,
          opcode,
          payload,
          h.message_counter
        )

        :ok
    end
  end

  defp send_unsecured(socket, addr, port, counter, exchange_id, opcode, payload, ack_counter) do
    frame = encode_unsecured(counter, exchange_id, opcode, payload, true, ack_counter)
    :ok = :gen_udp.send(socket, addr, port, frame)
  end

  defp encode_unsecured(counter, exchange_id, opcode, payload, needs_ack, ack_counter \\ nil) do
    header = %Header{session_id: 0, message_counter: counter}

    proto = %ProtoHeader{
      initiator: false,
      needs_ack: needs_ack,
      ack_counter: ack_counter,
      opcode: ProtocolID.opcode(:secure_channel, opcode),
      exchange_id: exchange_id,
      protocol_id: ProtocolID.protocol_id(:secure_channel),
      payload: payload
    }

    IO.iodata_to_binary(MessageCodec.encode(header, proto))
  end
end
