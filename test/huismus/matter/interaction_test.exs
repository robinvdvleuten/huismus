defmodule Huismus.Matter.InteractionTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Huismus.Matter.{Channel, Interaction, Session}
  alias MatterEx.{IM, TLV}

  setup do
    {:ok, controller_socket} = :gen_udp.open(0, [:binary, :inet, active: true])
    {:ok, peer_socket} = :gen_udp.open(0, [:binary, :inet, active: true])
    {:ok, peer_port} = :inet.port(peer_socket)

    {:ok, session} =
      GenServer.start_link(Session, {{127, 0, 0, 1}, peer_port, [attempt_timeout: 150]})

    on_exit(fn ->
      Session.close(session)
      :gen_udp.close(peer_socket)
      :gen_udp.close(controller_socket)
    end)

    state = :sys.get_state(session)
    {:ok, controller_port} = :inet.port(state.channel.socket)

    peer = %Channel{
      socket: peer_socket,
      peer: {{127, 0, 0, 1}, controller_port},
      node_id: 1,
      counter: 1,
      session: nil
    }

    %{session: session, peer: peer}
  end

  test "write/5 omits DataVersion, retries on MRP, and succeeds on WriteResponse(0)", %{
    session: session,
    peer: peer
  } do
    task = Task.async(fn -> Interaction.write(session, 1, 0x0201, 0x0012, {:int, -250}) end)

    # First transmission: drop it to verify MRP retransmission.
    assert_receive {:udp, _sock, _addr, _port, frame}, 1_000
    assert_receive {:udp, _sock, _addr, _port, ^frame}, 500

    assert {:ok, peer, %{opcode: :write_request, message_counter: counter} = req} =
             Channel.receive_frame(peer, frame)

    decoded = TLV.decode(req.payload)
    [write_ib] = decoded[2]
    # DataVersion (tag 0) MUST be omitted so writes are unconditional.
    refute Map.has_key?(write_ib, 0)

    assert write_ib[1] == [1, 0x0201, 0x0012] or
             write_ib[1] == %{2 => 1, 3 => 0x0201, 4 => 0x0012}

    assert write_ib[2] == -250

    # Send standalone ACK first, then WriteResponse(0).
    peer = Channel.send_ack(peer, req.exchange_id, counter)

    resp =
      IM.encode(%IM.WriteResponse{
        write_responses: [%{path: %{endpoint: 1, cluster: 0x0201, attribute: 0x0012}, status: 0}]
      })

    Channel.send_response(peer, req, :interaction_model, :write_response, resp, nil)

    assert Task.await(task, 2_000) == :ok
    assert_receive {:udp, _sock, _addr, _port, ack_frame}, 1_000
    assert {:ok, _peer, %{opcode: :standalone_ack}} = Channel.receive_frame(peer, ack_frame)
  end

  test "write/5 returns attribute status errors and top-level StatusResponse errors", %{
    session: session,
    peer: peer
  } do
    task = Task.async(fn -> Interaction.write(session, 1, 0x0201, 0x001C, {:uint, 4}) end)
    assert_receive {:udp, _sock, _addr, _port, frame}, 1_000
    {:ok, peer, req} = Channel.receive_frame(peer, frame)

    resp =
      IM.encode(%IM.WriteResponse{
        write_responses: [
          %{path: %{endpoint: 1, cluster: 0x0201, attribute: 0x001C}, status: 0x87}
        ]
      })

    {peer, _, _} =
      Channel.send_response(
        peer,
        req,
        :interaction_model,
        :write_response,
        resp,
        req.message_counter
      )

    assert Task.await(task, 2_000) == {:error, {:status, 0x87}}
    assert_receive {:udp, _sock, _addr, _port, _ack}, 1_000

    task = Task.async(fn -> Interaction.write(session, 1, 0x0201, 0x001C, {:uint, 4}) end)
    assert_receive {:udp, _sock, _addr, _port, frame2}, 1_000
    {:ok, peer, req2} = Channel.receive_frame(peer, frame2)

    sr = IM.encode(%IM.StatusResponse{status: 0x7E})

    Channel.send_response(
      peer,
      req2,
      :interaction_model,
      :status_response,
      sr,
      req2.message_counter
    )

    assert Task.await(task, 2_000) == {:error, {:status, 0x7E}}
    assert_receive {:udp, _sock, _addr, _port, _ack2}, 1_000
  end

  test "write/5 logs unexpected replies instead of swallowing them", %{
    session: session,
    peer: peer
  } do
    log =
      capture_log(fn ->
        task = Task.async(fn -> Interaction.write(session, 1, 0x0201, 0x001C, {:uint, 4}) end)
        assert_receive {:udp, _sock, _addr, _port, frame}, 1_000
        {:ok, peer, req} = Channel.receive_frame(peer, frame)

        # Reply with an unexpected opcode (read_request).
        Channel.send_response(
          peer,
          req,
          :interaction_model,
          :read_request,
          <<>>,
          req.message_counter
        )

        assert Task.await(task, 2_000) == {:error, :unexpected_response}
      end)

    assert log =~ "Matter write received unexpected reply"
    assert log =~ "read_request"
  end

  test "subscribe/5 encodes EventRequests and ignores priming historical events", %{
    session: session,
    peer: peer
  } do
    attr_paths = [%{cluster: 0x0006, attribute: 0x0000}]
    event_paths = [%{cluster: 0x003B, is_urgent: true}]

    task =
      Task.async(fn ->
        Interaction.subscribe(session, attr_paths, 1, 60, event_paths)
      end)

    assert_receive {:udp, _sock, _addr, _port, frame}, 1_000
    {:ok, peer, %{opcode: :subscribe_request} = req} = Channel.receive_frame(peer, frame)

    decoded = TLV.decode(req.payload)
    assert [%{2 => 0x003B, 4 => true}] = decoded[4]

    # Priming ReportData includes both an attribute and a historical event.
    priming =
      IM.encode(%IM.ReportData{
        subscription_id: 77,
        attribute_reports: [
          {:data,
           %{
             version: 1,
             path: %{endpoint: 1, cluster: 0x0006, attribute: 0},
             value: {:bool, true}
           }}
        ],
        event_reports: [
          {:data,
           %{
             path: %{endpoint: 1, cluster: 0x003B, event: 0x01},
             event_number: 5,
             priority: 2,
             system_timestamp: 100,
             data: %{0 => {:uint, 1}}
           }}
        ]
      })

    peer =
      Channel.send_response(
        peer,
        req,
        :interaction_model,
        :report_data,
        priming,
        req.message_counter
      )
      |> elem(0)

    assert_receive {:udp, _sock, _addr, _port, status_frame}, 1_000
    {:ok, peer, status_msg} = Channel.receive_frame(peer, status_frame)
    assert status_msg.opcode == :status_response

    sub_resp = IM.encode(%IM.SubscribeResponse{subscription_id: 77, max_interval: 60})

    Channel.send_response(
      peer,
      req,
      :interaction_model,
      :subscribe_response,
      sub_resp,
      status_msg.message_counter
    )

    assert {:ok, %{{1, 0x0006, 0} => true}, %{subscription_id: 77, max_interval: 60}} =
             Task.await(task, 2_000)
  end
end
