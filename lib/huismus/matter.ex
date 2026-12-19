defmodule Huismus.Matter do
  @moduledoc """
  Huismus's Matter controller: its fabric, the device it paired, and the
  subscription to that device's sensors.

  The fabric lives in one file in the data dir. Pairing and unpairing talk to
  the device from the caller's process; this process only keeps the file and
  the subscription in step, so the page stays responsive meanwhile.
  """
  use GenServer

  require Logger

  alias Huismus.Matter.{Commissioner, Discovery, Fabric, Sensors, SetupCode}

  @supervisor Huismus.Matter.Supervisor

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "The paired device, `%{node_id: id, fabric_index: index}`, or nil."
  def device, do: fabric().device

  @doc """
  Pairs the device that is in commissioning mode and shows setup `code`, such
  as a code the Aqara app gives to add the hub to another controller.
  """
  def pair(code) do
    with %Fabric{device: nil} = fabric <- fabric(),
         {:ok, setup} <- SetupCode.parse(code),
         {:ok, address, port} <- Discovery.commissionable(setup.short_discriminator),
         {:ok, device} <- Commissioner.commission(address, port, setup.passcode, fabric) do
      GenServer.call(__MODULE__, {:paired, device})
    else
      %Fabric{} ->
        {:error, :already_paired}

      error ->
        Logger.warning("pairing failed: #{inspect(error)}")
        error
    end
  end

  @doc """
  Removes Huismus's fabric from the device, then forgets the device. With
  `force: true` it only forgets, for a device that is gone or was reset;
  then remove Huismus in the device's own app.
  """
  def unpair(opts \\ []) do
    fabric = fabric()

    with %{} = device <- fabric.device || {:error, :not_paired},
         :ok <- if(opts[:force], do: :ok, else: remove(fabric, device)) do
      GenServer.call(__MODULE__, :unpaired)
    end
  end

  defp remove(fabric, device) do
    with {:ok, address, port} <- Discovery.operational(fabric, device.node_id) do
      Commissioner.remove(address, port, fabric, device)
    end
  end

  defp fabric, do: GenServer.call(__MODULE__, :fabric)

  @impl true
  def init(nil) do
    path = Path.join(Application.fetch_env!(:huismus, :data_dir), "fabric")

    with {:ok, fabric} <- Fabric.load_or_create(path) do
      if fabric.device, do: start_sensors(fabric)
      {:ok, %{path: path, fabric: fabric}}
    end
  end

  @impl true
  def handle_call(:fabric, _from, state), do: {:reply, state.fabric, state}

  def handle_call({:paired, device}, _from, state), do: save(state, device)

  def handle_call(:unpaired, _from, state) do
    if pid = GenServer.whereis(Sensors), do: DynamicSupervisor.terminate_child(@supervisor, pid)
    save(state, nil)
  end

  defp save(state, device) do
    fabric = %{state.fabric | device: device}

    case Fabric.save(fabric, state.path) do
      :ok ->
        if device, do: start_sensors(fabric)
        {:reply, :ok, %{state | fabric: fabric}}

      {:error, reason} ->
        Logger.error("could not save the Matter fabric: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  defp start_sensors(fabric) do
    DynamicSupervisor.start_child(
      @supervisor,
      {Sensors, fabric: fabric, node_id: fabric.device.node_id}
    )
  end
end
