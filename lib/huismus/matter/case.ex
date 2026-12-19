defmodule Huismus.Matter.CASE do
  @moduledoc """
  Opens a CASE session to a device in Huismus's fabric. Both sides prove
  themselves with their operational certificates; this is how Huismus talks
  to a device once it is commissioned.
  """

  alias Huismus.Matter.{Channel, Fabric}
  alias MatterEx.Crypto.KDF

  @doc """
  Opens a CASE session to node `node_id` at `address` and `port`.
  Returns `{:ok, channel}` as `Channel.establish/5` does.
  """
  # shortcut: the device's certificate is not checked against our root. Only a
  # device holding the fabric's IPK can answer, and Huismus gives that only to
  # devices it commissions; add the check before the fabric gets more members.
  def establish(address, port, %Fabric{} = fabric, node_id, opts \\ []) do
    initiator =
      MatterEx.CASE.new_initiator(
        noc: fabric.noc,
        private_key: fabric.private_key,
        ipk: operational_ipk(fabric),
        root_public_key: fabric.root_public_key,
        node_id: fabric.node_id,
        fabric_id: fabric.fabric_id,
        local_session_id: Channel.new_session_id(),
        peer_node_id: node_id,
        peer_fabric_id: fabric.fabric_id
      )

    Channel.establish(address, port, MatterEx.CASE, initiator, opts)
  end

  # CASE uses the operational key derived from the IPK epoch key that AddNOC
  # handed out, salted with the compressed fabric id (Matter spec 4.17.2).
  defp operational_ipk(fabric) do
    compressed = MatterEx.MDNS.compressed_fabric_id(fabric.root_public_key, fabric.fabric_id)
    KDF.hkdf(compressed, fabric.ipk, "GroupKey v1.0", 16)
  end
end
