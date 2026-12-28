defmodule Huismus.Matter.CASE do
  @moduledoc """
  Opens a CASE session to a device in Huismus's fabric. Both sides prove
  themselves with their operational certificates; this is how Huismus talks
  to a device once it is commissioned.

  `MatterEx.CASE` runs the handshake, but only checks the device's signature
  with the key in the certificate the device sends. So this module also
  checks that certificate before MatterEx goes on: that Huismus's root
  signed it, for the node and fabric Huismus asked for. Without that, anyone
  with the fabric's IPK could pose as the device.
  """

  alias Huismus.Matter.{Certificate, Channel, Fabric, Session}
  alias MatterEx.CASE.Messages
  alias MatterEx.Crypto.Certificate, as: Crypto

  @doc """
  Opens a CASE session to node `node_id` at `address` and `port`.
  Returns `{:ok, session}` as `Session.establish/5` does.
  """
  def establish(address, port, %Fabric{} = fabric, node_id, opts \\ []) do
    initiator =
      MatterEx.CASE.new_initiator(
        noc: fabric.noc,
        private_key: fabric.private_key,
        ipk: Fabric.operational_ipk(fabric),
        root_public_key: fabric.root_public_key,
        node_id: fabric.node_id,
        fabric_id: fabric.fabric_id,
        local_session_id: Channel.new_session_id(),
        peer_node_id: node_id,
        peer_fabric_id: fabric.fabric_id
      )

    Session.establish(address, port, __MODULE__, initiator, opts)
  end

  @doc false
  def initiate(state), do: MatterEx.CASE.initiate(state)

  @doc false
  def handle(state, :case_sigma2, payload) do
    with :ok <- check_device(state, payload),
         do: MatterEx.CASE.handle(state, :case_sigma2, payload)
  end

  def handle(state, opcode, payload), do: MatterEx.CASE.handle(state, opcode, payload)

  # Decrypts Sigma2 the way MatterEx.CASE does (Matter spec 4.14.2.3) to read
  # the certificate the device sends.
  defp check_device(state, payload) do
    with {:ok, sigma2} <- Messages.decode_sigma2(payload),
         shared_secret = Crypto.ecdh(sigma2.responder_eph_pub, state.eph_priv),
         key =
           Messages.derive_sigma2_key(
             state.ipk,
             shared_secret,
             sigma2.responder_random,
             sigma2.responder_eph_pub,
             :crypto.hash(:sha256, state.transcript)
           ),
         {:ok, plaintext} <- Messages.decrypt_tbe(:sigma2, key, sigma2.encrypted2),
         {:ok, %{noc: noc, icac: nil}} <- Messages.decode_tbe_data2(plaintext) do
      Certificate.verify_noc(noc, state.root_public_key, state.peer_fabric_id, state.peer_node_id)
    else
      # Huismus's root signs node certificates itself, so its devices have none.
      {:ok, %{icac: _icac}} -> {:error, :untrusted_certificate}
      :error -> {:error, :decryption_failed}
      {:error, reason} -> {:error, reason}
    end
  end
end
