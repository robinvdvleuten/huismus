defmodule Huismus.Matter.PASETest do
  # The fake sensor has global names.
  use ExUnit.Case, async: false

  alias Huismus.Matter.{FakeSensor, PASE}

  @passcode 20_202_021

  setup do
    %{port: FakeSensor.serve(@passcode)}
  end

  test "opens a session with the right passcode", %{port: port} do
    assert {:ok, channel} = PASE.establish({127, 0, 0, 1}, port, @passcode)
    assert channel.session.auth_mode == :pase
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
