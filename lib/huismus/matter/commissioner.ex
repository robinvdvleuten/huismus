defmodule Huismus.Matter.Commissioner do
  @moduledoc """
  Commissions a device into Huismus's fabric: over a PASE session, the device
  gets Huismus's root certificate and its own operational certificate (NOC).
  Then Huismus connects with CASE, as it will from now on, and tells the
  device commissioning is complete.

  Huismus joins as one more fabric on the device. Fabrics of other
  controllers on it stay as they are.
  """

  alias Huismus.Matter.{CASE, Channel, Fabric, Interaction, PASE}
  alias MatterEx.Crypto.Certificate
  alias MatterEx.TLV

  @general_commissioning 0x0030
  @arm_fail_safe 0x00
  @commissioning_complete 0x04

  @operational_credentials 0x003E
  @csr_request 0x04
  @add_noc 0x06
  @remove_fabric 0x0A
  @add_trusted_root_certificate 0x0B

  # Until commissioning completes, the device undoes all of it once this runs out.
  @fail_safe_seconds 120

  @doc """
  Commissions the device at `address` and `port` that shows `passcode`.

  Returns `{:ok, %{node_id: id, fabric_index: index}}`: the node id the device
  got in the fabric, and the index the device gave the fabric.
  """
  # shortcut: the device's attestation (that it is a certified product) is not
  # checked; the setup code already shows this is the device the user means.
  # shortcut: no regulatory configuration, which only matters for devices that
  # still need a Wi-Fi or Thread network.
  def commission(address, port, passcode, %Fabric{} = fabric) do
    with {:ok, channel} <- PASE.establish(address, port, passcode),
         {:ok, device} <- close_after(channel, &add_to_fabric(&1, fabric)),
         {:ok, channel} <- CASE.establish(address, port, fabric, device.node_id),
         :ok <- close_after(channel, &complete/1) do
      {:ok, device}
    end
  end

  @doc """
  Removes Huismus's fabric from `device` at `address` and `port`. The device
  then forgets Huismus; other fabrics on it stay.
  """
  def remove(address, port, %Fabric{} = fabric, device) do
    with {:ok, channel} <- CASE.establish(address, port, fabric, device.node_id) do
      close_after(channel, fn channel ->
        fields = %{0 => {:uint, device.fabric_index}}

        with {:ok, _channel, _response} <-
               invoke_checked(channel, @operational_credentials, @remove_fabric, fields),
             do: :ok
      end)
    end
  end

  defp close_after(channel, fun) do
    result = fun.(channel)
    Channel.close(channel)
    result
  end

  # Disarms the fail-safe, so the device keeps what it got.
  defp complete(channel) do
    with {:ok, _channel, _response} <-
           invoke_checked(channel, @general_commissioning, @commissioning_complete, %{}),
         do: :ok
  end

  defp add_to_fabric(channel, fabric) do
    node_id = Fabric.new_node_id()
    nonce = :crypto.strong_rand_bytes(32)

    with {:ok, channel, _response} <-
           invoke_checked(channel, @general_commissioning, @arm_fail_safe, %{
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
         {:ok, _channel, %{1 => fabric_index}} <-
           invoke_checked(channel, @operational_credentials, @add_noc, %{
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

  # Commands with a response put their status in field 0; 0 is success.
  defp invoke_checked(channel, cluster, command, fields) do
    case invoke(channel, cluster, command, fields) do
      {:ok, channel, %{0 => 0} = response} -> {:ok, channel, response}
      {:ok, _channel, response} -> {:error, {:refused, response}}
      {:error, reason} -> {:error, reason}
    end
  end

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
