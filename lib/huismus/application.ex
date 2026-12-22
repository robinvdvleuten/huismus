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
      home(),
      # Start to serve requests, typically the last entry
      HuismusWeb.Endpoint
    ]

    # See https://elixir.hexdocs.pm/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Huismus.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Home forgets its devices when it stops, and the integrations announce them
  # only when they start, so they restart with it.
  defp home do
    # Each integration starts its own processes; see Huismus.Integration.
    # The Matter bridge comes after them, as it shows their devices; the
    # tests start their own, off the network.
    bridge =
      if Application.get_env(:huismus, :start_bridge, true),
        do: [{Huismus.Matter.Bridge, announce: true}],
        else: []

    integrations =
      supervisor(Huismus.Integration.Supervisor, Huismus.Integration.all() ++ bridge,
        strategy: :one_for_one
      )

    supervisor(Huismus.Home.Supervisor, [Huismus.Home, integrations], strategy: :rest_for_one)
  end

  defp supervisor(name, children, opts) do
    %{
      id: name,
      type: :supervisor,
      start: {Supervisor, :start_link, [children, [name: name] ++ opts]}
    }
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl true
  def config_change(changed, _new, removed) do
    HuismusWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
