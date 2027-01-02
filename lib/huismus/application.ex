defmodule Huismus.Application do
  # See https://elixir.hexdocs.pm/Application.html
  # for more information on OTP Applications
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    HuismusWeb.Auth.ensure_table()
    Huismus.Settings.ensure_table()

    children = [
      HuismusWeb.Telemetry,
      Huismus.Repo,
      {Ecto.Migrator,
       repos: Application.fetch_env!(:huismus, :ecto_repos), skip: skip_migrations?()},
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
    Huismus.Home.ensure_instances_table()

    # The Matter bridge exposes bridgeable devices (e.g. fans) from Home to
    # external controllers like Apple Home; the tests start their own, off the network.
    bridge =
      if Application.get_env(:huismus, :start_bridge, true),
        do: [{Huismus.Matter.Bridge, announce: true}],
        else: []

    # The tests start their own, with a database of their own.
    history =
      if Application.get_env(:huismus, :start_history, true),
        do: [Huismus.History.Recorder],
        else: []

    rules =
      if Application.get_env(:huismus, :start_rules, true), do: [Huismus.Rules.Runner], else: []

    children =
      [
        {Registry, keys: :unique, name: Huismus.Integration.Registry},
        {Registry, keys: :duplicate, name: Huismus.Mqtt.Registry},
        Huismus.Home,
        supervisor(Huismus.Mqtt.Broker.Supervisor, [], strategy: :one_for_one),
        supervisor(Huismus.Integration.Supervisor, bridge, strategy: :one_for_one),
        Huismus.Integration.Manager
      ] ++ history ++ rules

    supervisor(Huismus.Home.Supervisor, children, strategy: :rest_for_one)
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

  defp skip_migrations?() do
    # By default, sqlite migrations are run when using a release
    System.get_env("RELEASE_NAME") == nil
  end
end
