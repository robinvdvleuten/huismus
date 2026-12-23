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

  test "refuses a device whose certificate is not from Huismus, or for another node" do
    fabric = Fabric.new()
    # It has everything but the root's key, such as another device that knows the IPK.
    impostor = %{Fabric.new() | fabric_id: fabric.fabric_id}

    assert {:send, :case_sigma3, _payload, _state} = answer_of(fabric, fabric, 1)
    assert answer_of(fabric, impostor, 1) == {:error, :untrusted_certificate}
    assert answer_of(fabric, fabric, 2) == {:error, :wrong_peer}
  end

  # What Huismus makes of the Sigma2 of a device that says it is node 1, with
  # a certificate `issuer` gave to `certified_node_id`.
  defp answer_of(fabric, issuer, certified_node_id) do
    {public_key, private_key} = :crypto.generate_key(:ecdh, :prime256v1)

    shared = [
      ipk: Fabric.operational_ipk(fabric),
      root_public_key: fabric.root_public_key,
      fabric_id: fabric.fabric_id
    ]

    device =
      MatterEx.CASE.new_device(
        [
          noc: Fabric.issue_noc(issuer, public_key, certified_node_id),
          private_key: private_key,
          node_id: 1,
          local_session_id: 1
        ] ++ shared
      )

    huismus =
      MatterEx.CASE.new_initiator(
        [
          noc: fabric.noc,
          private_key: fabric.private_key,
          node_id: fabric.node_id,
          local_session_id: 2,
          peer_node_id: 1,
          peer_fabric_id: fabric.fabric_id
        ] ++ shared
      )

    {:send, :case_sigma1, sigma1, huismus} = CASE.initiate(huismus)
    {:reply, :case_sigma2, sigma2, _device} = MatterEx.CASE.handle(device, :case_sigma1, sigma1)
    CASE.handle(huismus, :case_sigma2, sigma2)
  end
end
