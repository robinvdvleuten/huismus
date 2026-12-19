defmodule Huismus.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      HuismusWeb.Telemetry,
      {DNSCluster, query: Application.get_env(:huismus, :dns_cluster_query) || :ignore},
      {Phoenix.PubSub, name: Huismus.PubSub},
      Huismus.Home
    ]

    # Each integration starts its own processes; see Huismus.Integration.
    children =
      children ++
        Huismus.Integration.all() ++
        [
          # Start to serve requests, typically the last entry
          HuismusWeb.Endpoint
        ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Huismus.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    HuismusWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
