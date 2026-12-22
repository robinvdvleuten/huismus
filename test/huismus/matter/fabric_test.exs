defmodule Huismus.Matter.FabricTest do
  use Huismus.DataCase, async: false

  alias Huismus.Matter.Fabric

  test "issues certificates for the fabric's node ids" do
    fabric = Fabric.new()
    {public_key, _private_key} = :crypto.generate_key(:ecdh, :prime256v1)
    node_id = Fabric.new_node_id()

    assert {:ok, %{node_id: ^node_id, fabric_id: fabric_id, public_key: ^public_key}} =
             MatterEx.CASE.Messages.decode_noc(Fabric.issue_noc(fabric, public_key, node_id))

    assert fabric_id == fabric.fabric_id
  end

  test "makes the fabric once" do
    Repo.delete_all(Huismus.Matter.Storage)

    assert {:ok, fabric} = Fabric.load_or_create()
    assert {:ok, ^fabric} = Fabric.load_or_create()
  end

  test "keeps its keys out of logs" do
    fabric = Fabric.new()
    shown = inspect(fabric, limit: :infinity)

    for key <- [fabric.root_private_key, fabric.private_key, fabric.ipk] do
      refute shown =~ inspect(key, limit: :infinity)
    end
  end
end
