defmodule Huismus.Itho.Broker do
  @moduledoc """
  The MQTT broker an Itho entry connects to, with the username and password
  from its options (or application config). Logs every message it receives and
  hands it to `Huismus.Itho`.
  """

  use MqttX.Server

  alias MqttX.Topic

  require Logger

  @bad_username_or_password 0x86

  @doc "The `MqttX.Server` name for `entry`."
  def server_name("itho"), do: __MODULE__
  def server_name(entry), do: :"huismus_itho_broker_#{entry}"

  def child_spec(opts) do
    opts = if is_list(opts), do: opts, else: []
    entry = Keyword.get(opts, :entry, "itho")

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
      id: {__MODULE__, entry},
      start:
        {MqttX.Server, :start_link,
         [
           __MODULE__,
           %{entry: entry, credentials: credentials},
           [name: server_name(entry), port: port]
         ]},
      type: :supervisor
    }
  end

  @impl true
  def init(%{entry: entry, credentials: credentials}),
    do: %{entry: entry, credentials: credentials, client_id: nil}

  @impl true
  def handle_connect(client_id, credentials, state) do
    if valid?(credentials, state.credentials) do
      Logger.info("connected: #{inspect(client_id)}")
      {:ok, %{state | client_id: client_id}}
    else
      Logger.warning("refused, wrong username or password: #{inspect(client_id)}")
      {:error, @bad_username_or_password, state}
    end
  end

  @impl true
  def handle_publish(topic, payload, _opts, state) do
    topic = Topic.flatten(topic)
    Logger.info("#{topic} #{printable(payload)}")
    Huismus.Itho.record(state.entry, topic, payload)
    {:ok, state}
  end

  @impl true
  def handle_subscribe(topics, state) do
    Logger.info("subscribed: #{Enum.map_join(topics, ", ", &Topic.flatten(&1.topic))}")
    {:ok, Enum.map(topics, & &1.qos), state}
  end

  @impl true
  def handle_disconnect(reason, state) do
    Logger.info("disconnected: #{inspect(state.client_id)} #{inspect(reason)}")
    :ok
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
