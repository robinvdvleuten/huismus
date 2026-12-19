defmodule Huismus.Itho.Broker do
  @moduledoc """
  The MQTT broker the Itho add-on connects to, with the username and password
  from the config. Logs every message it receives and hands it to
  `Huismus.Itho`.
  """

  use MqttX.Server

  alias MqttX.Topic

  require Logger

  @bad_username_or_password 0x86

  def child_spec(_opts) do
    credentials = %{
      username: Application.fetch_env!(:huismus, :mqtt_username),
      password: Application.fetch_env!(:huismus, :mqtt_password)
    }

    port = Application.fetch_env!(:huismus, :mqtt_port)

    %{
      id: __MODULE__,
      start:
        {MqttX.Server, :start_link, [__MODULE__, credentials, [name: __MODULE__, port: port]]},
      type: :supervisor
    }
  end

  @impl true
  def init(credentials), do: %{credentials: credentials, client_id: nil}

  @impl true
  def handle_connect(client_id, credentials, state) do
    if valid?(credentials, state.credentials) do
      Logger.info("connected: #{inspect(client_id)}")
      Huismus.Itho.connected(client_id)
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
    Huismus.Itho.record(topic, payload)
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
