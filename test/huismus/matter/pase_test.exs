defmodule Huismus.Matter.PASETest do
  use ExUnit.Case, async: true

  alias Huismus.Matter.{FakeSensor, PASE}

  @passcode 20_202_021

  setup do
    start_supervised!(FakeSensor)

    # No :mdns option, so the fake device does not announce itself on the network.
    node =
      start_supervised!(
        {MatterEx.Node,
         device: FakeSensor,
         port: 0,
         tcp: false,
         passcode: @passcode,
         salt: :crypto.strong_rand_bytes(32),
         iterations: 1000}
      )

    %{port: MatterEx.Node.port(node)}
  end

  test "opens a session with the right passcode", %{port: port} do
    assert {:ok, connection} = PASE.establish({127, 0, 0, 1}, port, @passcode)
    assert connection.session.auth_mode == :pase
  end

  test "fails with a wrong passcode", %{port: port} do
    assert {:error, :confirmation_failed} = PASE.establish({127, 0, 0, 1}, port, 12_345_678)
  end

  test "gives up when no device answers" do
    {:ok, silent} = :gen_udp.open(0, [:binary, active: false])
    {:ok, port} = :inet.port(silent)

    assert {:error, :timeout} =
             PASE.establish({127, 0, 0, 1}, port, @passcode, attempt_timeout: 10)
  end
end
