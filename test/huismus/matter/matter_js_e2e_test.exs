defmodule Huismus.Matter.MatterJsE2ETest do
  @moduledoc """
  End-to-end interoperability test against an independent Matter 1.4 stack
  (`matter.js` dummy bridge in `test/support/matter_hub/hub.mjs`).

  Excluded from `mix test` by default; run with:

      mix test --only matter_e2e
  """
  use HuismusWeb.ConnCase, async: false

  @moduletag :matter_e2e

  alias Huismus.{Home, Matter}
  alias Huismus.Matter.FakeMDNS

  @hub_script Path.expand("../../support/matter_hub/hub.mjs", __DIR__)
  @passcode 20_202_021
  @discriminator 3840

  setup do
    on_exit(fn ->
      for %{node_id: node_id} <- Matter.nodes(), do: Matter.forget(node_id)
    end)

    port = start_hub()
    ready = recv_event(port)
    assert %{"event" => "ready", "port" => udp_port, "manualCode" => manual_code} = ready

    on_exit(fn -> stop_hub(port) end)

    %{hub: port, udp_port: udp_port, manual_code: manual_code}
  end

  test "pairs, subscribes to bridged sensors, controls shade, and unpairs against matter.js", %{
    hub: hub,
    udp_port: udp_port,
    manual_code: manual_code
  } do
    # Point Huismus mDNS discovery at the local matter.js bridge port so the test
    # stays isolated from any real Matter devices on the LAN.
    FakeMDNS.serve(udp_port)
    Home.subscribe()

    assert :ok = Matter.pair(manual_code)
    assert [%{node_id: node_id}] = Matter.nodes()

    # Wait for bridged climate sensor + shade to be announced and report initial values.
    assert_receive {:state_changed, %{key: "humidity", new: 0.5, device_id: climate_id}}, 10_000

    assert_receive {:state_changed, %{key: "temperature", new: 21.5, device_id: ^climate_id}},
                   10_000

    assert_receive {:state_changed, %{key: "position", new: 1.0, device_id: shade_id}}, 10_000

    # Live subscription push from matter.js -> Huismus.
    send_cmd(hub, %{cmd: "set_humidity", value: 6180})
    assert %{"event" => "ok", "cmd" => "set_humidity"} = recv_event(hub)

    assert_receive {:state_changed, %{device_id: ^climate_id, key: "humidity", new: 0.618}},
                   10_000

    send_cmd(hub, %{cmd: "set_temperature", value: 2340})
    assert %{"event" => "ok", "cmd" => "set_temperature"} = recv_event(hub)

    assert_receive {:state_changed, %{device_id: ^climate_id, key: "temperature", new: 23.4}},
                   10_000

    # Command from Huismus -> matter.js shade (0.25 open = 7500 lift percent 100ths closed).
    assert :ok = Home.command(shade_id, %{"position" => 0.25})
    assert_receive {:state_changed, %{device_id: ^shade_id, key: "position", new: 0.25}}, 10_000

    send_cmd(hub, %{cmd: "get_state"})

    assert %{"event" => "state", "position" => 7500, "fabrics" => 1, "sessions" => 1} =
             recv_event(hub)

    # Restarting the Matter controller sends CloseSession cleanly so no orphaned session stays on the hub.
    :ok = Supervisor.terminate_child(Huismus.Integration.Supervisor, {Matter, "matter"})
    flush()

    send_cmd(hub, %{cmd: "get_state"})
    assert %{"event" => "state", "fabrics" => 1, "sessions" => 0} = recv_event(hub)

    {:ok, _pid} = Supervisor.restart_child(Huismus.Integration.Supervisor, {Matter, "matter"})
    assert_receive {:device_updated, ^climate_id}, 10_000
    assert_receive {:availability_changed, %{available: true}}, 10_000

    send_cmd(hub, %{cmd: "get_state"})
    assert %{"event" => "state", "fabrics" => 1, "sessions" => 1} = recv_event(hub)

    # Unpair removes Huismus's fabric from the matter.js bridge.
    assert :ok = Matter.unpair(node_id)
    assert Matter.nodes() == []

    send_cmd(hub, %{cmd: "get_state"})
    assert %{"event" => "state", "fabrics" => 0, "sessions" => 0} = recv_event(hub)
  end

  defp start_hub do
    node = System.find_executable("node") || flunk("node executable not found on PATH")

    Port.open({:spawn_executable, node}, [
      :binary,
      :exit_status,
      {:line, 65_536},
      {:args,
       [
         @hub_script,
         "--passcode",
         Integer.to_string(@passcode),
         "--discriminator",
         Integer.to_string(@discriminator)
       ]}
    ])
  end

  defp stop_hub(port) do
    if Port.info(port) != nil, do: Port.close(port)
  end

  defp send_cmd(port, map) do
    Port.command(port, JSON.encode!(map) <> "\n")
  end

  defp flush do
    receive do
      _msg -> flush()
    after
      0 -> :ok
    end
  end

  defp recv_event(port, timeout \\ 15_000) do
    receive do
      {^port, {:data, {:eol, line}}} ->
        JSON.decode!(line)

      {^port, {:exit_status, status}} ->
        flunk("matter.js dummy hub exited unexpectedly with status #{status}")
    after
      timeout ->
        flunk("timed out waiting for event from matter.js dummy hub")
    end
  end
end
