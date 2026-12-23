defmodule HuismusWeb.Router do
  use HuismusWeb, :router

  pipeline :browser do
    plug :accepts, ["html"]
    plug :fetch_session
    plug :fetch_live_flash
    plug :put_root_layout, html: {HuismusWeb.Layouts, :root}
    plug :protect_from_forgery
    plug :put_secure_browser_headers
  end

  pipeline :api do
    plug :accepts, ["json"]
  end

  scope "/", HuismusWeb do
    pipe_through :browser

    live "/", HomeLive
    live "/devices/:id", DeviceLive
    live "/areas/:id", AreaLive
    live "/rules", RulesLive
    live "/rules/new", RuleLive
    live "/rules/:id", RuleLive
    live "/integrations", IntegrationsLive
  end

  # Other scopes may use custom stacks.
  # scope "/api", HuismusWeb do
  #   pipe_through :api
  # end
end
