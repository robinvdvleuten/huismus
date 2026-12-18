defmodule Huismus.Matter.Sensors do
  @moduledoc """
  Keeps a subscription to the humidity sensors of one commissioned device,
  such as the sensors behind an Aqara hub, with their latest readings.

  Every change is broadcast on `Huismus.PubSub` as `{:sensors, readings}`.
  When the device stays quiet for longer than the subscription allows, for
  example after a restart, it connects again.
  """
  use GenServer

  require Logger

  alias Huismus.Matter.{CASE, Channel, Discovery, Interaction}

  @pubsub_topic "sensors"

  @relative_humidity 0x0405
  @measured_value 0x0000
  # Bridges name the devices behind them here.
  @bridged_device_basic_information 0x0039
  @node_label 0x0005

  @paths [
    %{cluster: @relative_humidity, attribute: @measured_value},
    %{cluster: @bridged_device_basic_information, attribute: @node_label}
  ]

  @min_interval 1
  @max_interval 60
  # How long past the promised interval to wait before connecting again.
  @grace_ms 30_000
  @max_retry_ms 60_000

  @doc """
  Starts the subscription to node `:node_id` of `:fabric`. It finds the
  node's address with mDNS on every connect, so it follows a new address.
  """
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def subscribe, do: Phoenix.PubSub.subscribe(Huismus.PubSub, @pubsub_topic)

  @doc """
  The latest readings, `%{endpoint => %{name: "Badkamer", humidity: 61.8}}`;
  empty when no device is connected.
  """
  def readings do
    if GenServer.whereis(__MODULE__), do: GenServer.call(__MODULE__, :readings), else: %{}
  end

  @impl true
  def init(opts) do
    state = %{
      opts: opts,
      channel: nil,
      subscription_id: nil,
      humidity: %{},
      names: %{},
      max_interval: @max_interval,
      quiet_timer: nil,
      retry_ms: 1_000
    }

    {:ok, state, {:continue, :connect}}
  end

  @impl true
  def handle_continue(:connect, state), do: {:noreply, connect(state)}

  @impl true
  def handle_call(:readings, _from, state), do: {:reply, readings(state), state}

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
    {:noreply, connect(%{state | channel: nil})}
  end

  # A frame from a closed socket, or a timer that was replaced.
  def handle_info(_message, state), do: {:noreply, state}

  defp connect(state) do
    opts = state.opts

    with {:ok, address, port} <- Discovery.operational(opts[:fabric], opts[:node_id]),
         {:ok, channel} <- CASE.establish(address, port, opts[:fabric], opts[:node_id]),
         {:ok, channel, values, subscription} <-
           subscribe_or_close(channel) do
      Logger.info("subscribed to Matter node #{opts[:node_id]}")
      Channel.receive_once(channel)

      %{
        state
        | channel: channel,
          subscription_id: subscription.subscription_id,
          max_interval: subscription.max_interval,
          retry_ms: 1_000
      }
      |> put_values(values)
      |> watch()
    else
      {:error, reason} ->
        Logger.warning("could not subscribe to Matter device: #{inspect(reason)}")
        Process.send_after(self(), :connect, state.retry_ms)
        %{state | retry_ms: min(state.retry_ms * 2, @max_retry_ms)}
    end
  end

  defp subscribe_or_close(channel) do
    case Interaction.subscribe(channel, @paths, @min_interval, @max_interval) do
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
    state =
      Enum.reduce(values, state, fn
        {{endpoint, @relative_humidity, @measured_value}, value}, state ->
          # The device reports hundredths of a percent; nil before a first reading.
          put_in(state, [:humidity, endpoint], value && value / 100)

        {{endpoint, @bridged_device_basic_information, @node_label}, name}, state ->
          put_in(state, [:names, endpoint], name)

        _other, state ->
          state
      end)

    Phoenix.PubSub.broadcast(Huismus.PubSub, @pubsub_topic, {:sensors, readings(state)})
    state
  end

  defp readings(state) do
    Map.new(state.humidity, fn {endpoint, humidity} ->
      {endpoint, %{name: state.names[endpoint], humidity: humidity}}
    end)
  end
end
