defmodule Huismus.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children =
      [HuismusWeb.Telemetry, {Phoenix.PubSub, name: Huismus.PubSub}, Huismus.Home] ++
        Huismus.Integration.all() ++ [HuismusWeb.Endpoint]

    Supervisor.start_link(children, strategy: :one_for_one, name: Huismus.Supervisor)
  end

  @impl true
  def config_change(changed, _new, removed) do
    HuismusWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
