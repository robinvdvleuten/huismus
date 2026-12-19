defmodule Huismus.Matter.CASETest do
  # The fake sensor has global names.
  use ExUnit.Case, async: false

  alias Huismus.Matter.{CASE, Commissioner, Fabric, FakeSensor}

  @passcode 20_202_021

  test "refuses a fabric the device does not know" do
    port = FakeSensor.serve(@passcode)

    {:ok, %{node_id: node_id}} =
      Commissioner.commission({127, 0, 0, 1}, port, @passcode, Fabric.new())

    assert {:error, :decryption_failed} =
             CASE.establish({127, 0, 0, 1}, port, Fabric.new(), node_id, attempt_timeout: 100)
  end
end
