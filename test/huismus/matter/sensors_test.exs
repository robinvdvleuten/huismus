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

    fabric = Fabric.new()
    {:ok, node} = Commissioner.commission({127, 0, 0, 1}, port, @passcode, fabric)
    fabric = Fabric.put_node(fabric, node)
    sensors = start_supervised!({Sensors, fabric: fabric, node: node})
    on_exit(fn -> Home.remove_entry("matter") end)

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
    Home.subscribe()

    hub = %Channel{
      socket: socket,
      peer: {{127, 0, 0, 1}, sensors_port},
      session: other_end(session_state.channel.session)
    }

    [%{id: id}] = Home.devices()

    %{
      hub: hub,
      id: id,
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
    assert Process.alive?(sensors)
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

  defp accept(hub, frame) do
    {:ok, hub, %{opcode: :invoke_request, message_counter: counter} = command} =
      Channel.receive_frame(hub, frame)

    path = %{endpoint: 2, cluster: 0x0102, command: 0x05}

    answer =
      IM.encode(%IM.InvokeResponse{invoke_responses: [{:status, %{path: path, status: 0}}]})

    Channel.send_response(hub, command, :interaction_model, :invoke_response, answer, counter)
  end
end
