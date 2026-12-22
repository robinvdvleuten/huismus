defmodule Huismus.Matter.Fabric do
  @moduledoc """
  Huismus's own Matter fabric: the root certificate authority every device it
  commissions trusts, and Huismus's own identity in it.

  Losing this loses every pairing Huismus made. It is kept in the database;
  restoring that restores the pairings. Devices keep the fabrics of their other controllers,
  such as the Aqara app, so those never depend on it.
  """

  alias Huismus.Matter.{Certificate, Storage}

  @key "huismus/fabric"

  # Keeps the keys out of logs and crash reports.
  @derive {Inspect, except: [:root_private_key, :private_key, :ipk]}
  defstruct [
    :fabric_id,
    :rcac_id,
    :root_public_key,
    :root_private_key,
    :root_cert,
    :ipk,
    :node_id,
    :private_key,
    :noc,
    # The device Huismus commissioned: %{node_id, fabric_index}, or nil.
    # shortcut: one device, the hub; make this a map once Huismus pairs more.
    :device
  ]

  # shortcut: Huismus has no vendor id of its own, so it uses the first test
  # vendor id; get one from the CSA if a device ever refuses it.
  @vendor_id 0xFFF1

  # Operational node ids run up to 0xFFFF_FFEF_FFFF_FFFF; above are reserved.
  @max_node_id 0xFFFF_FFEF_FFFF_FFFF

  def vendor_id, do: @vendor_id

  @doc "Creates a fabric with a new root key and a new identity for Huismus."
  def new do
    {root_public_key, root_private_key} = keypair()
    rcac_id = random_id(0xFFFF_FFFF_FFFF_FFFF)

    root = %Certificate{
      serial: Certificate.serial(),
      issuer: [rcac_id: rcac_id],
      subject: [rcac_id: rcac_id],
      not_before: not_before(),
      public_key: root_public_key,
      ca: true,
      key_usage: [:key_cert_sign, :crl_sign],
      subject_key_id: Certificate.key_id(root_public_key),
      authority_key_id: Certificate.key_id(root_public_key)
    }

    {root_cert, _der} = Certificate.sign(root, root_private_key)
    {public_key, private_key} = keypair()

    fabric = %__MODULE__{
      fabric_id: random_id(0xFFFF_FFFF_FFFF_FFFF),
      rcac_id: rcac_id,
      root_public_key: root_public_key,
      root_private_key: root_private_key,
      root_cert: root_cert,
      ipk: :crypto.strong_rand_bytes(16),
      node_id: new_node_id(),
      private_key: private_key
    }

    %{fabric | noc: issue_noc(fabric, public_key, fabric.node_id)}
  end

  @doc "A random operational node id for a device joining the fabric."
  def new_node_id, do: random_id(@max_node_id)

  @doc "Issues the operational certificate (NOC) for `node_id`, in TLV form."
  def issue_noc(%__MODULE__{} = fabric, public_key, node_id) do
    cert = %Certificate{
      serial: Certificate.serial(),
      issuer: [rcac_id: fabric.rcac_id],
      subject: [node_id: node_id, fabric_id: fabric.fabric_id],
      not_before: not_before(),
      public_key: public_key,
      key_usage: [:digital_signature],
      ext_key_usage: [:client_auth, :server_auth],
      subject_key_id: Certificate.key_id(public_key),
      authority_key_id: Certificate.key_id(fabric.root_public_key)
    }

    {noc, _der} = Certificate.sign(cert, fabric.root_private_key)
    noc
  end

  @doc "The compressed fabric id, which names the fabric's nodes in mDNS."
  def compressed_id(%__MODULE__{} = fabric),
    do: MatterEx.MDNS.compressed_fabric_id(fabric.root_public_key, fabric.fabric_id)

  @doc """
  The key CASE uses: derived from the IPK epoch key that AddNOC handed out,
  salted with the compressed fabric id (Matter spec 4.17.2).
  """
  def operational_ipk(%__MODULE__{} = fabric),
    do: MatterEx.Crypto.KDF.hkdf(compressed_id(fabric), fabric.ipk, "GroupKey v1.0", 16)

  @doc "Reads Huismus's fabric from the database, or makes it when there is none."
  def load_or_create do
    case Storage.get(@key) do
      {:ok, binary} ->
        # Not :safe: that refuses atoms no loaded module has made yet, such as
        # :fabric_index at boot. Only Huismus writes this value.
        {:ok, :erlang.binary_to_term(binary)}

      :error ->
        fabric = new()
        with :ok <- save(fabric), do: {:ok, fabric}
    end
  end

  @doc "Writes the fabric to the database, in place of the one there."
  def save(%__MODULE__{} = fabric), do: Storage.put(@key, :erlang.term_to_binary(fabric))

  defp keypair, do: :crypto.generate_key(:ecdh, :prime256v1)

  defp random_id(max),
    do: :crypto.strong_rand_bytes(8) |> :binary.decode_unsigned() |> rem(max) |> Kernel.+(1)

  # An hour back, so a device whose clock runs a little behind accepts it too.
  defp not_before, do: DateTime.utc_now() |> DateTime.add(-3600) |> DateTime.truncate(:second)
end
