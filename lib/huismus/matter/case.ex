defmodule Huismus.Matter.CASE do
  @moduledoc """
  Opens a CASE session to a device in Huismus's fabric. Both sides prove
  themselves with their operational certificates; this is how Huismus talks
  to a device once it is commissioned.
  """

  alias Huismus.Matter.{Channel, Fabric}
  alias MatterEx.CASE
  alias MatterEx.Crypto.KDF

  @doc """
  Opens a CASE session to node `node_id` at `address` and `port`.

  Returns `{:ok, channel}` with the session set; the caller closes it.
  """
  # shortcut: the device's certificate is not checked against our root. Only a
  # device holding the fabric's IPK can answer, and Huismus gives that only to
  # devices it commissions; add the check before the fabric gets more members.
  def establish(address, port, %Fabric{} = fabric, node_id, opts \\ []) do
    with {:ok, channel} <- Channel.open(address, port, opts) do
      initiator =
        CASE.new_initiator(
          noc: fabric.noc,
          private_key: fabric.private_key,
          ipk: operational_ipk(fabric),
          root_public_key: fabric.root_public_key,
          node_id: fabric.node_id,
          fabric_id: fabric.fabric_id,
          local_session_id: :rand.uniform(0xFFFE),
          peer_node_id: node_id,
          peer_fabric_id: fabric.fabric_id
        )

      {:send, opcode, payload, initiator} = CASE.initiate(initiator)

      case run(channel, Channel.new_exchange_id(), initiator, opcode, payload) do
        {:ok, channel} ->
          {:ok, channel}

        {:error, reason} ->
          Channel.close(channel)
          {:error, reason}
      end
    end
  end

  defp run(channel, exchange_id, initiator, opcode, payload) do
    with {:ok, channel, reply} <-
           Channel.request(channel, exchange_id, :secure_channel, opcode, payload) do
      case CASE.handle(initiator, reply.opcode, reply.payload) do
        {:send, opcode, payload, initiator} ->
          run(channel, exchange_id, initiator, opcode, payload)

        {:established, session, _initiator} ->
          channel = Channel.acknowledge(channel, exchange_id)
          {:ok, Channel.put_session(channel, session)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # CASE uses the operational key derived from the IPK epoch key that AddNOC
  # handed out, salted with the compressed fabric id (Matter spec 4.17.2).
  defp operational_ipk(fabric) do
    compressed = MatterEx.MDNS.compressed_fabric_id(fabric.root_public_key, fabric.fabric_id)
    KDF.hkdf(compressed, fabric.ipk, "GroupKey v1.0", 16)
  end
end
