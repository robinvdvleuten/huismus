defmodule Huismus.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    credentials = %{
      username: Application.fetch_env!(:huismus, :mqtt_username),
      password: Application.fetch_env!(:huismus, :mqtt_password)
    }

    broker_opts = [name: Huismus.Broker, port: Application.fetch_env!(:huismus, :mqtt_port)]

    children = [
      %{
        id: Huismus.Broker,
        start: {MqttX.Server, :start_link, [Huismus.Broker, credentials, broker_opts]},
        type: :supervisor
      }
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Huismus.Supervisor)
  end
end
