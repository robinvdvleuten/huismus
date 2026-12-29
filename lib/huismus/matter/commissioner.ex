defmodule Huismus.Matter.Commissioner do
  @moduledoc """
  Commissions a device into Huismus's fabric: over a PASE session, the device
  gets Huismus's root certificate and its own operational certificate (NOC).
  Then Huismus connects with CASE, as it will from now on, and tells the
  device commissioning is complete.

  Huismus joins as one more fabric on the device. Fabrics of other
  controllers on it stay as they are.
  """

  require Logger

  alias Huismus.Matter.{CASE, Fabric, Interaction, PASE, Session}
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
  def commission(address, port, passcode, %Fabric{} = fabric, opts \\ []) do
    on_progress = Keyword.get(opts, :on_progress, fn _ -> :ok end)

    session_opts = [
      on_event: fn
        {:busy_retry, MatterEx.PASE, wait_ms, attempt, max} ->
          on_progress.({:busy_retry, :pase, wait_ms, attempt, max})

        {:busy_retry, CASE, wait_ms, attempt, max} ->
          on_progress.({:busy_retry, :case, wait_ms, attempt, max})

        _other ->
          :ok
      end
    ]

    on_progress.({:step, :pase})

    # Keep the PASE session open until CommissioningComplete disarms the fail-safe:
    # sending CloseSession on PASE earlier causes spec-compliant peers to expire
    # the fail-safe immediately and revoke the pending fabric before CASE Sigma1.
    with {:ok, pase_session} <- PASE.establish(address, port, passcode, session_opts) do
      try do
        on_progress.({:step, :commission})

        with {:ok, device} <- add_to_fabric(pase_session, fabric),
             _ = on_progress.({:step, :verify}),
             {:ok, case_session} <-
               CASE.establish(address, port, fabric, device.node_id, session_opts),
             :ok <- close_after(case_session, &complete/1) do
          {:ok, device}
        end
      after
        Session.close(pase_session)
      end
    end
  end

  @doc """
  Removes Huismus's fabric from `device` at `address` and `port`. The device
  then forgets Huismus; other fabrics on it stay.
  """
  def remove(address, port, %Fabric{} = fabric, device) do
    with {:ok, session} <- CASE.establish(address, port, fabric, device.node_id) do
      close_after(session, fn session ->
        fields = %{0 => {:uint, device.fabric_index}}

        with {:ok, _response} <-
               invoke_checked(session, @operational_credentials, @remove_fabric, fields),
             do: :ok
      end)
    end
  end

  defp close_after(session, fun) do
    result = fun.(session)
    Session.close(session)
    result
  end

  defp complete(session) do
    with {:ok, _response} <-
           invoke_checked(session, @general_commissioning, @commissioning_complete, %{}),
         do: :ok
  end

  defp add_to_fabric(session, fabric) do
    node_id = Fabric.new_node_id()
    nonce = :crypto.strong_rand_bytes(32)

    with {:ok, _response} <-
           invoke_checked(session, @general_commissioning, @arm_fail_safe, %{
             0 => {:uint, @fail_safe_seconds},
             1 => {:uint, 0}
           }),
         {:ok, %{0 => elements}} <-
           invoke(session, @operational_credentials, @csr_request, %{0 => {:bytes, nonce}}),
         {:ok, public_key} <- csr_public_key(elements, nonce),
         {:ok, _} <-
           invoke(session, @operational_credentials, @add_trusted_root_certificate, %{
             0 => {:bytes, fabric.root_cert}
           }),
         {:ok, %{1 => fabric_index}} <-
           invoke_checked(session, @operational_credentials, @add_noc, %{
             0 => {:bytes, Fabric.issue_noc(fabric, public_key, node_id)},
             2 => {:bytes, fabric.ipk},
             3 => {:uint, fabric.node_id},
             4 => {:uint, Fabric.vendor_id()}
           }) do
      {:ok, %{node_id: node_id, fabric_index: fabric_index}}
    else
      {:ok, response} -> {:error, {:refused, response}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp invoke(session, cluster, command, fields),
    do: Interaction.invoke(session, 0, cluster, command, fields)

  # Commands with a response put their status in field 0; 0 is success.
  # OperationalCredentials NOCResponse status codes (Matter Core Spec §11.18.5.1):
  # 5 = FabricConflict, 9 = TableFull.
  defp invoke_checked(session, cluster, command, fields) do
    case invoke(session, cluster, command, fields) do
      {:ok, %{0 => 0} = response} ->
        {:ok, response}

      {:ok, %{0 => 5}} when cluster == @operational_credentials ->
        {:error, {:refused, :fabric_conflict}}

      {:ok, %{0 => 9}} when cluster == @operational_credentials ->
        {:error, {:refused, :table_full}}

      {:ok, response} ->
        {:error, {:refused, response}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp csr_public_key(elements, nonce) do
    case TLV.decode(elements) do
      %{1 => csr, 2 => ^nonce} ->
        {:ok, Certificate.pubkey_from_csr(csr)}

      other ->
        Logger.warning("Matter CSR response invalid or nonce mismatch: #{inspect(other)}")
        {:error, :invalid_csr}
    end
  rescue
    error ->
      Logger.warning("Matter CSR decode failed: #{Exception.message(error)}")
      {:error, :invalid_csr}
  end
end
