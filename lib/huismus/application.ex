defmodule Huismus.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      HuismusWeb.Telemetry,
      {Phoenix.PubSub, name: Huismus.PubSub},
      Huismus.Home,
      Huismus.Itho,
      broker(),
      {DynamicSupervisor, name: Huismus.Matter.Supervisor},
      Huismus.Matter,
      # Start to serve requests, typically the last entry
      HuismusWeb.Endpoint
    ]

    opts = [strategy: :one_for_one, name: Huismus.Supervisor]
    Supervisor.start_link(children, opts)
  end

  defp broker do
    credentials = %{
      username: Application.fetch_env!(:huismus, :mqtt_username),
      password: Application.fetch_env!(:huismus, :mqtt_password)
    }

    port = Application.fetch_env!(:huismus, :mqtt_port)

    %{
      id: Huismus.Broker,
      start:
        {MqttX.Server, :start_link,
         [Huismus.Broker, credentials, [name: Huismus.Broker, port: port]]},
      type: :supervisor
    }
  end

  @impl true
  def config_change(changed, _new, removed) do
    HuismusWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
