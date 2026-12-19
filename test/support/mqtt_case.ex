defmodule Huismus.MqttCase do
  @moduledoc """
  Connects a test client to the broker, the way the add-on does.
  """

  # Hands every message the client receives to the test process.
  defmodule Handler do
    @moduledoc false
    def handle_mqtt_event(:message, {topic, payload, _packet}, pid) do
      send(pid, {:mqtt, MqttX.Topic.flatten(topic), payload})
      pid
    end

    def handle_mqtt_event(_event, _data, pid), do: pid
  end

  # The add-on speaks MQTT 3.1.1, which is protocol version 4.
  def connect(opts \\ []) do
    [
      host: "localhost",
      port: Application.fetch_env!(:huismus, :mqtt_port),
      client_id: "nrg-itho-test",
      protocol_version: 4,
      username: Application.fetch_env!(:huismus, :mqtt_username),
      password: Application.fetch_env!(:huismus, :mqtt_password),
      await_connect: true,
      handler: Handler,
      handler_state: self()
    ]
    |> Keyword.merge(opts)
    |> MqttX.Client.connect()
  end

  # The client is not linked to the test, so each test disconnects its own.
  def disconnect_on_exit(client) do
    ExUnit.Callbacks.on_exit(fn ->
      if Process.alive?(client), do: MqttX.Client.disconnect(client)
    end)

    client
  end
end
