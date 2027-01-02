defmodule Huismus.Mqtt.Broker do
  @moduledoc """
  The shared embedded MQTT broker used by `Huismus.Itho` and `Huismus.Mqtt`
  (Home Assistant MQTT Discovery).

  Authenticates clients using constant-time SHA-256 comparison against the
  configured username and password, fans out inbound publishes to subscribed
  MQTT clients (honoring `no_local` via `:publisher`), and dispatches broker
  events (`{:publish, topic, payload, opts}`, `{:subscribe, topics, client_id}`,
  `{:connect, client_id}`, `{:disconnect, client_id}`) to callbacks registered
  in `Huismus.Mqtt.Registry`.
  """

  use MqttX.Server

  alias MqttX.Topic

  require Logger

  @bad_username_or_password 0x86
  @registry Huismus.Mqtt.Registry

  @doc "Whether the broker is configured and enabled to run."
  def configured? do
    broker = Huismus.Integration.Entries.broker()
    broker.enabled and broker.configured?
  end

  @doc "The TCP port the broker listens on."
  def port do
    case Huismus.Integration.Manager.broker_status() do
      %{port: port} when is_integer(port) -> port
      _ -> Huismus.Integration.Entries.broker().port
    end
  end

  @doc "The registered `MqttX.Server` listener name."
  def server_name, do: __MODULE__

  @doc "The duplicate-key registry holding broker event callbacks."
  def registry, do: @registry

  @doc """
  Registers a 1-arity callback for broker events. The registration is tied to
  the calling process and cleaned up automatically when it exits.
  """
  def register(callback) when is_function(callback, 1) do
    case Registry.register(@registry, :events, callback) do
      {:ok, _pid} -> :ok
      {:error, _reason} = error -> error
    end
  end

  @doc "Publishes a message from Huismus to all matching subscribed MQTT clients."
  def publish(topic, payload, opts \\ %{qos: 0}) do
    case MqttX.Server.deliver(__MODULE__, topic, payload, opts) do
      {:ok, _count} = ok ->
        ok

      {:error, reason} = error ->
        Logger.warning("MQTT publish failed on #{topic}: #{inspect(reason)}")
        error
    end
  end

  def child_spec(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)

    credentials = %{
      username:
        Keyword.get_lazy(opts, :username, fn ->
          Application.fetch_env!(:huismus, :mqtt_username)
        end),
      password:
        Keyword.get_lazy(opts, :password, fn ->
          Application.fetch_env!(:huismus, :mqtt_password)
        end)
    }

    port = Keyword.get_lazy(opts, :port, fn -> Application.fetch_env!(:huismus, :mqtt_port) end)

    %{
      id: __MODULE__,
      start:
        {MqttX.Server, :start_link,
         [
           __MODULE__,
           %{credentials: credentials},
           [name: name, port: port]
         ]},
      type: :supervisor
    }
  end

  @impl true
  def init(%{credentials: credentials}), do: %{credentials: credentials, client_id: nil}

  @impl true
  def handle_connect(client_id, credentials, state) do
    if valid?(credentials, state.credentials) do
      Logger.info("connected: #{inspect(client_id)}")
      dispatch({:connect, client_id})
      {:ok, %{state | client_id: client_id}}
    else
      Logger.warning("refused, wrong username or password: #{inspect(client_id)}")
      {:error, @bad_username_or_password, state}
    end
  end

  @impl true
  def handle_publish(topic, payload, opts, state) do
    topic = Topic.flatten(topic)
    Logger.info("#{topic} #{printable(payload)}")

    case MqttX.Server.deliver(topic, payload, Map.put(opts, :publisher, state.client_id)) do
      {:ok, _count} ->
        :ok

      {:error, reason} ->
        Logger.warning("MQTT fan-out failed on #{topic}: #{inspect(reason)}")
    end

    dispatch({:publish, topic, payload, opts})
    {:ok, state}
  end

  @impl true
  def handle_subscribe(topics, state) do
    flattened = Enum.map(topics, &Topic.flatten(&1.topic))
    Logger.info("subscribed: #{Enum.join(flattened, ", ")}")
    # Defer dispatch until after MqttX records the subscription and sends SUBACK,
    # so handlers (e.g. MQTT birth messages) can deliver to the subscriber immediately.
    send(self(), {:dispatch_subscribe, flattened, state.client_id})
    {:ok, Enum.map(topics, & &1.qos), state}
  end

  @impl true
  def handle_info({:dispatch_subscribe, flattened, client_id}, state) do
    dispatch({:subscribe, flattened, client_id})
    {:ok, state}
  end

  def handle_info(_message, state), do: {:ok, state}

  @impl true
  def handle_disconnect(reason, state) do
    Logger.info("disconnected: #{inspect(state.client_id)} #{inspect(reason)}")
    if state.client_id != nil, do: dispatch({:disconnect, state.client_id})
    :ok
  end

  defp dispatch(event) do
    Registry.dispatch(@registry, :events, fn entries ->
      for {_pid, callback} <- entries, do: callback.(event)
    end)
  end

  defp printable(payload), do: if(String.printable?(payload), do: payload, else: inspect(payload))

  # Hashing first gives both sides the same length, which hash_equals/2 needs.
  defp valid?(given, expected) do
    :crypto.hash_equals(digest(given), digest(expected))
  end

  defp digest(credentials) do
    :crypto.hash(
      :sha256,
      :erlang.term_to_binary({credentials[:username], credentials[:password]})
    )
  end
end
