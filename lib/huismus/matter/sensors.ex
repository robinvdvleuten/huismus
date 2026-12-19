defmodule Huismus.Matter.Sensors do
  @moduledoc """
  Keeps a subscription to one commissioned node, such as an Aqara hub with
  the sensors, smoke alarms and curtains behind it, and announces and
  reports them to `Huismus.Home`.

  When the node stays quiet for longer than the subscription allows, for
  example after a restart, it is marked unavailable and connected again.
  """
  use GenServer

  require Logger

  alias Huismus.Home
  alias Huismus.Matter.{CASE, Channel, Device, Discovery, Fabric, Interaction}

  @min_interval 1
  @max_interval 60
  # How long past the promised interval to wait before connecting again.
  @grace_ms 30_000
  @first_retry_ms 1_000
  @max_retry_ms 60_000

  @doc """
  Starts the subscription to the device `fabric` paired. It finds the
  device's address with mDNS on every connect, so it follows a new address.
  """
  def start_link(fabric), do: GenServer.start_link(__MODULE__, fabric, name: __MODULE__)

  @impl true
  def init(fabric) do
    state = %{
      fabric: fabric,
      channel: nil,
      subscription_id: nil,
      node_uid: Base.encode16(Fabric.compressed_id(fabric)) <> "-#{fabric.device.node_id}",
      values: %{},
      announced: %{},
      max_interval: @max_interval,
      quiet_timer: nil,
      retry_ms: @first_retry_ms
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_info(:connect, state), do: {:noreply, connect(state)}

  def handle_info({:udp, socket, address, port, data}, %{channel: %{socket: socket}} = state) do
    state =
      with true <- {address, port} == state.channel.peer,
           {:ok, channel, message} <- Channel.receive_frame(state.channel, data),
           {:ok, channel, subscription_id, values} <- Interaction.report(channel, message) do
        state = %{state | channel: channel}

        if subscription_id == state.subscription_id,
          do: state |> put_values(values) |> watch(),
          else: state
      else
        _ -> state
      end

    Channel.receive_once(state.channel)
    {:noreply, state}
  end

  def handle_info({:quiet, id}, %{quiet_timer: {id, _timer}} = state) do
    Logger.warning("Matter device went quiet, connecting again")
    Channel.close(state.channel)
    unavailable(state)
    {:noreply, connect(%{state | channel: nil})}
  end

  # A frame from a closed socket, or a timer that was replaced.
  def handle_info(_message, state), do: {:noreply, state}

  defp connect(state) do
    fabric = state.fabric
    node_id = fabric.device.node_id

    with {:ok, address, port} <- Discovery.operational(fabric, node_id),
         {:ok, channel} <- CASE.establish(address, port, fabric, node_id),
         {:ok, channel, values, subscription} <-
           subscribe_or_close(channel) do
      Logger.info("subscribed to Matter node #{node_id}")
      Channel.receive_once(channel)

      %{
        state
        | channel: channel,
          subscription_id: subscription.subscription_id,
          max_interval: subscription.max_interval,
          retry_ms: @first_retry_ms
      }
      |> put_values(values)
      |> available()
      |> watch()
    else
      {:error, reason} ->
        Logger.warning("could not subscribe to Matter device: #{inspect(reason)}")
        unavailable(state)
        Process.send_after(self(), :connect, state.retry_ms)
        %{state | retry_ms: min(state.retry_ms * 2, @max_retry_ms)}
    end
  end

  defp subscribe_or_close(channel) do
    case Interaction.subscribe(channel, Device.paths(), @min_interval, @max_interval) do
      {:ok, _channel, _values, _subscription} = ok ->
        ok

      error ->
        Channel.close(channel)
        error
    end
  end

  # Every report restarts the countdown; the device promised one at least
  # every max_interval seconds.
  defp watch(state) do
    with {_id, timer} <- state.quiet_timer, do: Process.cancel_timer(timer)
    id = make_ref()
    timer = Process.send_after(self(), {:quiet, id}, state.max_interval * 1_000 + @grace_ms)
    %{state | quiet_timer: {id, timer}}
  end

  defp put_values(state, values) when values == %{}, do: state

  defp put_values(state, values) do
    all = Map.merge(state.values, values)
    devices = Device.devices(all, state.node_uid, Map.keys(values))

    announced =
      Map.new(devices, fn device ->
        description = Map.take(device, [:uid, :name, :via, :capabilities])

        if state.announced[device.uid] != description,
          do: Home.announce(entry(), description)

        {device.uid, description}
      end)

    if Map.keys(announced) != Map.keys(state.announced),
      do: Home.synced(entry(), Map.keys(announced))

    for device <- devices do
      if device.values != %{}, do: Home.report(entry(), device.uid, device.values)
      if is_boolean(device.reachable), do: Home.available(entry(), device.uid, device.reachable)
    end

    %{state | values: all, announced: announced}
  end

  # Only the node: the core counts the devices behind it unavailable with it.
  defp available(state) do
    Home.available(entry(), Device.node_uid(state.values, state.node_uid), true)
    state
  end

  defp unavailable(state) do
    if state.announced != %{},
      do: Home.available(entry(), Device.node_uid(state.values, state.node_uid), false)

    state
  end

  defp entry, do: Huismus.Matter.manifest().id
end
