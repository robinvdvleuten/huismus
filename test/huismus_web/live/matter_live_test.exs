defmodule HuismusWeb.MatterLiveTest do
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.Matter
  alias Huismus.Matter.{FakeMDNS, FakeSensor}
  alias MatterEx.Protocol.{MessageCodec, ProtocolID, StatusReport}
  alias MatterEx.Protocol.MessageCodec.{Header, ProtoHeader}

  @passcode 20_202_021

  setup do
    on_exit(fn ->
      for %{node_id: node_id} <- Matter.nodes(), do: Matter.forget(node_id)
    end)
  end

  test "shows actionable inline error, failed step, technical details, and diagnostics on pairing failure",
       %{conn: conn} do
    {:ok, peer} = :gen_udp.open(0, [:binary, :inet, active: false])
    {:ok, port} = :inet.port(peer)
    FakeMDNS.serve(port)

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

        header = %Header{session_id: 0, message_counter: 1}

        proto = %ProtoHeader{
          initiator: false,
          needs_ack: true,
          ack_counter: h.message_counter,
          opcode: ProtocolID.opcode(:secure_channel, :status_report),
          exchange_id: p.exchange_id,
          protocol_id: ProtocolID.protocol_id(:secure_channel),
          payload: sr
        }

        :ok =
          :gen_udp.send(
            peer,
            addr,
            from_port,
            IO.iodata_to_binary(MessageCodec.encode(header, proto))
          )
      end)

    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.MatterLive)

    view |> form("#pair-form", setup_code: code) |> render_submit()
    html = render_async(view, 5_000)

    Task.await(task, 5_000)
    :gen_udp.close(peer)

    assert has_element?(view, "#matter-pairing-status")

    assert has_element?(
             view,
             "#matter-pairing-error-headline",
             "The device rejected the pairing request."
           )

    assert has_element?(view, "#matter-pairing-details")
    assert html =~ "PASE"
    assert html =~ "127.0.0.1:#{port}"
    assert html =~ "StatusReport: invalid_parameter (0x0002)"
    assert has_element?(view, "#matter-diagnostics")
    assert has_element?(view, "#matter-events")

    view |> element("#dismiss-pairing-status") |> render_click()
    refute has_element?(view, "#matter-pairing-status")
  end

  test "shows per-node connection status and recent events after pairing", %{conn: conn} do
    FakeSensor.serve(@passcode) |> FakeMDNS.serve()
    code = MatterEx.SetupPayload.manual_pairing_code(passcode: @passcode, discriminator: 3840)
    Matter.subscribe()
    {:ok, view, _html} = live_isolated(conn, HuismusWeb.MatterLive)

    view |> form("#pair-form", setup_code: code) |> render_submit()
    assert render_async(view, 10_000) =~ "Paired."
    refute has_element?(view, "#matter-pairing-status")

    [%{node_id: node_id}] = Matter.nodes()
    wait_for_connected(view, node_id)

    assert has_element?(view, "#matter-node-status-#{node_id}", "Connected")
    assert has_element?(view, "#matter-diagnostics")
    assert has_element?(view, "#copy-matter-diagnostics")
  end

  defp wait_for_connected(view, node_id) do
    _ = :sys.get_state(view.pid)

    unless has_element?(view, "#matter-node-status-#{node_id}", "Connected") do
      assert_receive :matter_status_changed, 5_000
      wait_for_connected(view, node_id)
    end
  end
end
