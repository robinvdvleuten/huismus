defmodule Huismus.Matter.SensorsTest do
  # The fake sensor, the fake responder and Sensors have global names.
  use Huismus.DataCase, async: false

  alias Huismus.Home
  alias Huismus.Matter.{Channel, Commissioner, Fabric, FakeMDNS, FakeSensor, Sensors}
  alias MatterEx.IM
  alias MatterEx.Protocol.Counter

  @passcode 20_202_021
  @attempt_ms 200

  # Pairs a real (fake) sensor, then the test takes over its end of the
  # session, so it decides which messages get lost.
  setup do
    port = FakeSensor.serve(@passcode)
    FakeMDNS.serve(port)
    # Lift and PositionAwareLift, so the shade can be set.
    FakeSensor.update_attribute(2, :window_covering, :feature_map, 0b101)

    Home.subscribe()
    fabric = Fabric.new()
    {:ok, node} = Commissioner.commission({127, 0, 0, 1}, port, @passcode, fabric)
    fabric = Fabric.put_node(fabric, node)
    sensors = start_supervised!({Sensors, fabric: fabric, node: node})
    on_exit(fn -> Home.remove_entry("matter") end)

    assert_receive {:availability_changed, %{available: true}}, 5_000
    flush_mailbox()
    sensors_state = :sys.get_state(sensors)
    session = sensors_state.session

    FakeSensor.stop_node(@passcode)
    {:ok, socket} = :gen_udp.open(0, [:binary, ip: {127, 0, 0, 1}, active: true])
    on_exit(fn -> :gen_udp.close(socket) end)
    {:ok, hub_port} = :inet.port(socket)

    session_state =
      :sys.replace_state(session, fn state ->
        channel = %{
          state.channel
          | attempt_timeout: @attempt_ms,
            peer: {{127, 0, 0, 1}, hub_port}
        }

        %{state | channel: channel}
      end)

    {:ok, sensors_port} = :inet.port(session_state.channel.socket)

    hub = %Channel{
      socket: socket,
      peer: {{127, 0, 0, 1}, sensors_port},
      session: other_end(session_state.channel.session)
    }

    [%{id: id}] = Home.devices()

    %{
      hub: hub,
      id: id,
      node: node,
      sensors: sensors,
      session: session,
      subscription_id: sensors_state.subscription_id
    }
  end

  defp other_end(session) do
    {last_counter, _seen} = session.counter.peer_windows[:peer]

    %{
      session
      | local_session_id: session.peer_session_id,
        peer_session_id: session.local_session_id,
        encrypt_key: session.decrypt_key,
        decrypt_key: session.encrypt_key,
        local_node_id: session.peer_node_id,
        peer_node_id: session.local_node_id,
        counter: Counter.new(last_counter + 100)
    }
  end

  defp report(hub, exchange_id, subscription_id, changes, more? \\ false) do
    report = %IM.ReportData{
      subscription_id: subscription_id,
      more_chunked_messages: more?,
      attribute_reports:
        for({{endpoint, cluster, attribute}, value} <- changes) do
          path = %{endpoint: endpoint, cluster: cluster, attribute: attribute}
          {:data, %{version: 1, path: path, value: value}}
        end
    }

    Channel.send_request(hub, exchange_id, :interaction_model, :report_data, IM.encode(report))
  end

  test "answers a report again when its answer got lost", context do
    %{hub: hub, id: id, subscription_id: subscription_id} = context
    humidity = [{{1, 0x0405, 0}, {:uint, 3330}}]
    {hub, frame, counter} = report(hub, 1, subscription_id, humidity)
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", new: 0.333}}
    assert_receive {:udp, _socket, _address, _port, lost}

    # Without the answer the hub sends its report again.
    Channel.resend(hub, frame)
    assert_receive {:udp, _socket, _address, _port, ack} when ack != lost
    assert {:ok, hub, message} = Channel.receive_frame(hub, ack)
    assert %{opcode: :standalone_ack, ack_counter: ^counter, exchange_id: 1} = message

    # And until the hub has it, the answer comes again too.
    assert_receive {:udp, _socket, _address, _port, ^lost}, 2 * @attempt_ms

    assert {:ok, hub, %{opcode: :status_response, message_counter: answer_counter}} =
             Channel.receive_frame(hub, lost)

    Channel.send_ack(hub, 1, answer_counter)
    refute_receive {:udp, _socket, _address, _port, ^lost}, 2 * @attempt_ms
  end

  test "takes a list that is split over two messages as one", context do
    %{hub: hub, sensors: sensors, subscription_id: subscription_id} = context
    parts = {0, 0x001D, 0x0003}

    {hub, _frame, _counter} = report(hub, 1, subscription_id, [{parts, {:array, []}}], true)
    assert_receive {:udp, _socket, _address, _port, answer}
    # Not half of it: that would drop the devices on the missing endpoints.
    assert :sys.get_state(sensors).values[parts] == [1, 2]

    {:ok, hub, _message} = Channel.receive_frame(hub, answer)
    rest = [{parts, {:uint, 1}}, {parts, {:uint, 2}}, {parts, {:uint, 3}}]
    report(hub, 1, subscription_id, rest)
    assert_receive {:udp, _socket, _address, _port, _answer}
    assert :sys.get_state(sensors).values[parts] == [1, 2, 3]
  end

  test "waits for an answer to every attempt of a command", %{hub: hub, id: id} do
    command = Task.async(fn -> Home.command(id, %{"position" => 0.25}) end)
    assert_receive {:udp, _socket, _address, _port, frame}
    for _ <- 2..5, do: assert_receive({:udp, _socket, _address, _port, ^frame}, 2 * @attempt_ms)

    accept(hub, frame)
    assert Task.await(command) == :ok
    assert_receive {:udp, _socket, _address, _port, _ack}

    # Without any answer there is no sixth.
    command = Task.async(fn -> Home.command(id, %{"position" => 0.5}) end)
    assert_receive {:udp, _socket, _address, _port, frame}
    for _ <- 2..5, do: assert_receive({:udp, _socket, _address, _port, ^frame}, 2 * @attempt_ms)
    assert Task.await(command) == {:error, :unavailable}
    refute_received {:udp, _socket, _address, _port, ^frame}
  end

  test "sends a command again after the network was away", %{hub: hub, id: id, session: session} do
    %{channel: %{peer: peer}} = :sys.get_state(session)
    # Sending there fails, as it does without a network.
    away = {{255, 255, 255, 255}, 5540}
    :sys.replace_state(session, &put_in(&1.channel.peer, away))
    command = Task.async(fn -> Home.command(id, %{"position" => 0.25}) end)
    refute_receive {:udp, _socket, _address, _port, _frame}, 50

    :sys.replace_state(session, &put_in(&1.channel.peer, peer))
    assert_receive {:udp, _socket, _address, _port, frame}, 2 * @attempt_ms
    accept(hub, frame)
    assert Task.await(command) == :ok
  end

  test "keeps the session's keys out of what a crash logs", %{session: session} do
    state = :sys.get_state(session)
    printed = inspect(state, limit: :infinity, printable_limit: :infinity)

    for key <- [state.channel.session.encrypt_key, state.channel.session.decrypt_key],
        do: refute(printed =~ inspect(key, limit: :infinity))
  end

  test "omits source_node_id on unicast encrypted frames and sends CloseSession on close", %{
    hub: hub,
    id: id,
    session: session
  } do
    alias MatterEx.Protocol.MessageCodec.Header
    alias MatterEx.Protocol.StatusReport

    command = Task.async(fn -> Home.command(id, %{"position" => 0.25}) end)
    assert_receive {:udp, _socket, _address, _port, frame}

    # Matter Core Spec §4.4.1.4: unicast encrypted headers MUST omit source_node_id (S = 0).
    assert {:ok, %Header{source_node_id: nil}, _rest} = Header.decode(frame)
    accept(hub, frame)
    assert Task.await(command) == :ok
    assert_receive {:udp, _socket, _address, _port, _ack}

    # Closing the session sends an unreliable CloseSession StatusReport (0x0003).
    :ok = Huismus.Matter.Session.close(session)
    assert_receive {:udp, _socket, _address, _port, close_frame}

    assert {:ok, _hub, %{opcode: :status_report, needs_ack: false, payload: payload}} =
             Channel.receive_frame(hub, close_frame)

    assert {:ok, %StatusReport{general_code: 0, protocol_id: 0, protocol_code: 0x0003}} =
             StatusReport.decode(payload)
  end

  test "replies INVALID_SUBSCRIPTION for a stale subscription id", %{
    hub: hub,
    subscription_id: subscription_id
  } do
    humidity = [{{1, 0x0405, 0}, {:uint, 9999}}]
    {hub, _frame, _counter} = report(hub, 42, subscription_id + 99, humidity)

    assert_receive {:udp, _socket, _address, _port, reply}

    assert {:ok, _hub, %{opcode: :status_response, payload: payload}} =
             Channel.receive_frame(hub, reply)

    assert {:ok, %IM.StatusResponse{status: 0x7D}} = IM.decode(:status_response, payload)
    refute_receive {:state_changed, _}, 50
  end

  test "sends CloseSession when Sensors is stopped by its supervisor", %{
    hub: hub,
    node: node,
    sensors: sensors
  } do
    alias MatterEx.Protocol.StatusReport

    ref = Process.monitor(sensors)
    :ok = stop_supervised({Sensors, "matter", node.node_id})
    assert_receive {:DOWN, ^ref, :process, ^sensors, :shutdown}

    assert_receive {:udp, _socket, _address, _port, close_frame}, 1_000

    assert {:ok, _hub, %{opcode: :status_report, needs_ack: false, payload: payload}} =
             Channel.receive_frame(hub, close_frame)

    assert {:ok, %StatusReport{general_code: 0, protocol_id: 0, protocol_code: 0x0003}} =
             StatusReport.decode(payload)
  end

  test "handles inbound CloseSession from peer without echoing CloseSession or crashing Sensors",
       %{
         hub: hub,
         id: id,
         sensors: sensors,
         session: session
       } do
    session_ref = Process.monitor(session)
    _hub = Channel.send_close_session(hub)

    assert_receive {:DOWN, ^session_ref, :process, ^session, :normal}, 1_000
    assert_receive {:availability_changed, %{device_id: ^id, available: false}}, 1_000

    # Sensors stayed alive and scheduled a reconnect with backoff instead of crashing.
    state = :sys.get_state(sensors)
    assert state.session == nil
    assert state.connect_timer != nil

    # No CloseSession echoed back on the dead session.
    refute_receive {:udp, _socket, _address, _port, _frame}, 100
  end

  test "acknowledges late unsolicited responses immediately without leaking acks", %{
    hub: hub,
    session: session
  } do
    late = %{exchange_id: 9999, initiator: true}

    {_hub, _frame, counter} =
      Channel.send_response(
        hub,
        late,
        :interaction_model,
        :status_response,
        IM.encode(%IM.StatusResponse{status: 0})
      )

    assert_receive {:udp, _socket, _address, _port, ack_frame}, 1_000

    assert {:ok, _hub, %{opcode: :standalone_ack, exchange_id: 9999, ack_counter: ^counter}} =
             Channel.receive_frame(hub, ack_frame)

    assert :sys.get_state(session).acks == %{}
  end

  test "masks replay window bitmap to 32 bits across counter jumps", %{
    hub: hub,
    session: session,
    subscription_id: subscription_id
  } do
    # Jump peer counter by 100 to verify the bitmap never grows past 32 bits.
    jumped_hub =
      put_in(hub.session.counter.local_counter, hub.session.counter.local_counter + 100)

    {_hub, _frame, _counter} =
      report(jumped_hub, 55, subscription_id, [{{1, 0x0405, 0}, {:uint, 4500}}])

    assert_receive {:udp, _socket, _address, _port, _answer}, 1_000

    %{channel: %{session: %{counter: %{peer_windows: %{peer: {_max, bitmap}}}}}} =
      :sys.get_state(session)

    assert bitmap <= 0xFFFFFFFF
  end

  test "does not trigger static ReadRequest when PartsList report is unchanged", %{
    hub: hub,
    subscription_id: subscription_id
  } do
    parts = {0, 0x001D, 0x0003}

    {_hub, _frame, _counter} =
      report(hub, 60, subscription_id, [{parts, {:array, [{:uint, 1}, {:uint, 2}]}}])

    assert_receive {:udp, _socket, _address, _port, answer}, 1_000
    assert {:ok, _hub, %{opcode: :status_response}} = Channel.receive_frame(hub, answer)

    # No follow-up ReadRequest should be sent because PartsList did not change.
    refute_receive {:udp, _socket, _address, _port, _read_req}, 150
  end

  test "dispatches InvokeRequest and WriteRequest commands and handles live Switch events", %{
    hub: hub,
    sensors: sensors,
    subscription_id: subscription_id
  } do
    # Announce a light, thermostat, and switch button behind the hub.
    switch_and_light = [
      {{0, 0x001D, 0x0003}, {:array, [{:uint, 1}, {:uint, 2}, {:uint, 3}]}},
      {{3, 0x0039, 0x0005}, {:string, "Desk Light"}},
      {{3, 0x0039, 0x0012}, {:string, "desk-light"}},
      {{3, 0x0039, 0x0011}, {:bool, true}},
      {{3, 0x0006, 0x0000}, {:bool, false}},
      {{3, 0x0008, 0x0000}, {:uint, 0}},
      {{3, 0x0201, 0x0012}, {:int, 2000}},
      {{3, 0x003B, 0xFFFC}, {:uint, 0x02}}
    ]

    {hub, _frame, _counter} = report(hub, 70, subscription_id, switch_and_light)
    assert_receive {:udp, _socket, _address, _port, _answer}, 1_000
    assert_receive {:state_changed, %{device_id: light_id, key: "on", new: false}}, 1_000

    # Adding endpoint 3 to PartsList triggers a static ReadRequest; answer it cleanly.
    assert_receive {:udp, _socket, _address, _port, read_frame}, 1_000

    {:ok, hub, %{opcode: :read_request, message_counter: read_c} = read_req} =
      Channel.receive_frame(hub, read_frame)

    empty_static = IM.encode(%IM.ReportData{more_chunked_messages: false})

    {hub, _, _} =
      Channel.send_response(hub, read_req, :interaction_model, :report_data, empty_static, read_c)

    assert_receive {:udp, _socket, _address, _port, _read_ack}, 1_000
    _ = :sys.get_state(sensors)

    # Fieldless On command (InvokeRequest)
    cmd = Task.async(fn -> Home.command(light_id, %{"on" => true}) end)
    assert_receive {:udp, _socket, _address, _port, frame}, 1_000

    {:ok, hub, %{opcode: :invoke_request, message_counter: c1} = req1} =
      Channel.receive_frame(hub, frame)

    assert {:ok,
            %IM.InvokeRequest{
              invoke_requests: [%{path: %{endpoint: 3, cluster: 0x0006, command: 0x01}}]
            }} =
             IM.decode(:invoke_request, req1.payload)

    inv_resp =
      IM.encode(%IM.InvokeResponse{
        invoke_responses: [
          {:status, %{path: %{endpoint: 3, cluster: 0x0006, command: 0x01}, status: 0}}
        ]
      })

    {hub, _, _} =
      Channel.send_response(hub, req1, :interaction_model, :invoke_response, inv_resp, c1)

    assert Task.await(cmd, 2_000) == :ok
    assert_receive {:udp, _socket, _address, _port, _ack1}, 1_000

    # WriteRequest command for thermostat target_temperature
    wcmd = Task.async(fn -> Home.command(light_id, %{"target_temperature" => 21.5}) end)
    assert_receive {:udp, _socket, _address, _port, wframe}, 1_000

    {:ok, hub, %{opcode: :write_request, message_counter: c2} = req2} =
      Channel.receive_frame(hub, wframe)

    write_resp =
      IM.encode(%IM.WriteResponse{
        write_responses: [%{path: %{endpoint: 3, cluster: 0x0201, attribute: 0x0012}, status: 0}]
      })

    {hub, _, _} =
      Channel.send_response(hub, req2, :interaction_model, :write_response, write_resp, c2)

    assert Task.await(wcmd, 2_000) == :ok
    assert_receive {:udp, _socket, _address, _port, _ack2}, 1_000

    # Two identical button press EventReports both emit state_changed!
    Enum.reduce([{71, 1}, {72, 2}], hub, fn {exch, ev_num}, hub ->
      ev_report =
        IM.encode(%IM.ReportData{
          subscription_id: subscription_id,
          event_reports: [
            {:data,
             %{
               path: %{endpoint: 3, cluster: 0x003B, event: 0x01},
               event_number: ev_num,
               priority: 2,
               system_timestamp: ev_num * 100,
               data: %{0 => {:uint, 1}}
             }}
          ]
        })

      {hub, _, _} = Channel.send_request(hub, exch, :interaction_model, :report_data, ev_report)
      assert_receive {:state_changed, %{device_id: ^light_id, key: "button", new: "press"}}, 1_000
      assert_receive {:udp, _socket, _address, _port, _ev_ack}, 1_000
      hub
    end)
  end

  defp accept(hub, frame) do
    {:ok, hub, %{opcode: :invoke_request, message_counter: counter} = command} =
      Channel.receive_frame(hub, frame)

    path = %{endpoint: 2, cluster: 0x0102, command: 0x05}

    answer =
      IM.encode(%IM.InvokeResponse{invoke_responses: [{:status, %{path: path, status: 0}}]})

    Channel.send_response(hub, command, :interaction_model, :invoke_response, answer, counter)
  end

  defp flush_mailbox do
    receive do
      _msg -> flush_mailbox()
    after
      0 -> :ok
    end
  end
end
