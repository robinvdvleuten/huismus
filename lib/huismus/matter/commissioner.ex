defmodule Huismus.Matter.Commissioner do
  @moduledoc """
  Commissions a device into Huismus's fabric: over a PASE session, the device
  gets Huismus's root certificate and its own operational certificate (NOC).

  Huismus joins as one more fabric on the device. Fabrics of other
  controllers on it stay as they are.
  """

  alias Huismus.Matter.{Channel, Fabric, Interaction, PASE}
  alias MatterEx.Crypto.Certificate
  alias MatterEx.TLV

  @general_commissioning 0x0030
  @arm_fail_safe 0x00

  @operational_credentials 0x003E
  @csr_request 0x04
  @add_noc 0x06
  @add_trusted_root_certificate 0x0B

  # Until commissioning completes, the device undoes all of it once this runs out.
  @fail_safe_seconds 120

  @doc """
  Commissions the device at `address` and `port` that shows `passcode`.

  Returns the node id the device got in the fabric.
  """
  # shortcut: the device's attestation (that it is a certified product) is not
  # checked; the setup code already shows this is the device the user means.
  # shortcut: no regulatory configuration, which only matters for devices that
  # still need a Wi-Fi or Thread network.
  def commission(address, port, passcode, %Fabric{} = fabric, opts \\ []) do
    with {:ok, channel} <- PASE.establish(address, port, passcode, opts) do
      result = add_to_fabric(channel, fabric)
      Channel.close(channel)
      result
    end
  end

  defp add_to_fabric(channel, fabric) do
    node_id = Fabric.new_node_id()
    nonce = :crypto.strong_rand_bytes(32)

    with {:ok, channel, %{0 => 0}} <-
           invoke(channel, @general_commissioning, @arm_fail_safe, %{
             0 => {:uint, @fail_safe_seconds},
             1 => {:uint, 0}
           }),
         {:ok, channel, %{0 => elements}} <-
           invoke(channel, @operational_credentials, @csr_request, %{0 => {:bytes, nonce}}),
         {:ok, public_key} <- csr_public_key(elements, nonce),
         {:ok, channel, _} <-
           invoke(channel, @operational_credentials, @add_trusted_root_certificate, %{
             0 => {:bytes, fabric.root_cert}
           }),
         {:ok, _channel, %{0 => 0, 1 => fabric_index}} <-
           invoke(channel, @operational_credentials, @add_noc, %{
             0 => {:bytes, Fabric.issue_noc(fabric, public_key, node_id)},
             2 => {:bytes, fabric.ipk},
             3 => {:uint, fabric.node_id},
             4 => {:uint, Fabric.vendor_id()}
           }) do
      {:ok, %{node_id: node_id, fabric_index: fabric_index}}
    else
      {:ok, _channel, response} -> {:error, {:refused, response}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp invoke(channel, cluster, command, fields),
    do: Interaction.invoke(channel, 0, cluster, command, fields)

  # The device signs a new key pair's CSR together with our nonce.
  defp csr_public_key(elements, nonce) do
    case TLV.decode(elements) do
      %{1 => csr, 2 => ^nonce} -> {:ok, Certificate.pubkey_from_csr(csr)}
      _ -> {:error, :invalid_csr}
    end
  rescue
    _ -> {:error, :invalid_csr}
  end
end
