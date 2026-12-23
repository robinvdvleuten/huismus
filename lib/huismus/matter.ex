defmodule Huismus.Matter do
  @moduledoc """
  Huismus's Matter controller: its fabric, the device it paired, and the
  subscription to that device's sensors.

  The fabric lives in the database. Pairing and unpairing talk to the device
  from the caller's process; this process only keeps the database and
  the subscription in step, so the page stays responsive meanwhile.
  """
  @behaviour Huismus.Integration

  use GenServer

  require Logger

  alias Huismus.Home
  alias Huismus.Matter.{Commissioner, Discovery, Fabric, Sensors, SetupCode}

  @entry "matter"
  @supervisor Huismus.Matter.Supervisor

  @doc "Starts the controller and the supervisor its subscription runs under."
  @impl Huismus.Integration
  def child_spec(_opts) do
    children = [
      {DynamicSupervisor, name: @supervisor},
      %{id: :controller, start: {__MODULE__, :start_link, [nil]}}
    ]

    %{
      id: __MODULE__,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [strategy: :rest_for_one]]}
    }
  end

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl Huismus.Integration
  def manifest,
    do: %{id: @entry, name: "Matter", contract: 1, kinds: [], section: HuismusWeb.MatterLive}

  # shortcut: one capability per command, as Matter devices have one
  # settable capability now; send one invoke per key when a device has more.
  @impl Huismus.Integration
  def command(uid, values) when map_size(values) == 1 do
    [{key, value}] = Map.to_list(values)
    Sensors.command(uid, key, value)
  end

  def command(_uid, _values), do: {:error, :not_settable}

  @doc "The paired device, `%{node_id: id, fabric_index: index}`, or nil."
  def device, do: fabric().device

  @doc """
  Pairs the device that is in commissioning mode and shows setup `code`, such
  as a code the Aqara app gives to add the hub to another controller.
  """
  def pair(code) do
    with %Fabric{device: nil} = fabric <- fabric(),
         {:ok, setup} <- SetupCode.parse(code),
         found = Discovery.commissionable(setup.short_discriminator),
         {:ok, device} <- commission(found, setup.passcode, fabric),
         :ok <- keep(fabric, device) do
      :ok
    else
      %Fabric{} ->
        {:error, :already_paired}

      error ->
        Logger.warning("pairing failed: #{inspect(error)}")
        error
    end
  end

  # Another device in pairing mode can match the code's short discriminator,
  # such as Huismus's own bridge; only the right one takes the passcode.
  defp commission(found, passcode, fabric) do
    Enum.reduce_while(found, {:error, :not_found}, fn {address, port}, _error ->
      case Commissioner.commission(address, port, passcode, fabric) do
        {:error, :confirmation_failed} = error -> {:cont, error}
        result -> {:halt, result}
      end
    end)
  end

  # A device that is not saved would keep a controller that does not know it.
  defp keep(fabric, device) do
    with {:error, _reason} = error <- GenServer.call(__MODULE__, {:paired, device}) do
      with {:error, reason} <- remove(fabric, device) do
        Logger.warning(
          "the device still has Huismus; remove it in the device's own app: #{inspect(reason)}"
        )
      end

      error
    end
  end

  defp remove(fabric, device) do
    with {:ok, address, port} <- Discovery.operational(fabric, device.node_id),
         do: Commissioner.remove(address, port, fabric, device)
  end

  @doc "Removes Huismus's fabric from the device, then forgets the device."
  def unpair do
    fabric = fabric()

    with %{} = device <- fabric.device || {:error, :not_paired},
         :ok <- remove(fabric, device) do
      GenServer.call(__MODULE__, :unpaired)
    end
  end

  @doc """
  Forgets the device without telling it, for a device that is gone or was
  reset; then remove Huismus in the device's own app.
  """
  def forget do
    if device(), do: GenServer.call(__MODULE__, :unpaired), else: {:error, :not_paired}
  end

  defp fabric, do: GenServer.call(__MODULE__, :fabric)

  @impl true
  def init(nil) do
    with {:ok, fabric} <- Fabric.load_or_create() do
      run_sensors(fabric)
      {:ok, %{fabric: fabric}}
    end
  end

  @impl true
  def handle_call(:fabric, _from, state), do: {:reply, state.fabric, state}

  def handle_call({:paired, device}, _from, state), do: save(state, device)
  def handle_call(:unpaired, _from, state), do: save(state, nil)

  defp save(state, device) do
    fabric = %{state.fabric | device: device}

    case Fabric.save(fabric) do
      :ok ->
        run_sensors(fabric)
        {:reply, :ok, %{state | fabric: fabric}}

      {:error, reason} ->
        Logger.error("could not save the Matter fabric: #{inspect(reason)}")
        {:reply, {:error, reason}, state}
    end
  end

  defp run_sensors(%Fabric{device: nil}) do
    if pid = GenServer.whereis(Sensors), do: DynamicSupervisor.terminate_child(@supervisor, pid)
    Home.remove_entry(@entry)
  end

  defp run_sensors(fabric), do: DynamicSupervisor.start_child(@supervisor, {Sensors, fabric})
end
