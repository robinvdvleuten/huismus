defmodule Huismus.Matter.CommissionerTest do
  # The fake sensor has global names.
  use ExUnit.Case, async: false

  alias Huismus.Matter.{Commissioner, Fabric, FakeSensor}

  @passcode 20_202_021

  setup do
    %{port: FakeSensor.serve(@passcode), fabric: Fabric.new()}
  end

  test "adds a device to Huismus's fabric", %{port: port, fabric: fabric} do
    assert {:ok, %{node_id: node_id, fabric_index: fabric_index}} =
             Commissioner.commission({127, 0, 0, 1}, port, @passcode, fabric)

    assert node_id > 0
    assert fabric_index > 0

    assert {:ok, roots} =
             FakeSensor.read_attribute(0, :operational_credentials, :trusted_root_certificates)

    assert fabric.root_cert in roots
  end

  test "adds nothing with a wrong passcode", %{port: port, fabric: fabric} do
    assert {:error, :confirmation_failed} =
             Commissioner.commission({127, 0, 0, 1}, port, 12_345_678, fabric)
  end
end
