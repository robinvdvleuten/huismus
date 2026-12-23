defmodule Huismus.Matter.FabricTest do
  use Huismus.DataCase, async: false

  alias Huismus.Matter.Fabric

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
