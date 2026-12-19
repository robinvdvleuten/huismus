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

  scope "/", HuismusWeb do
    pipe_through :browser

    live "/", HomeLive
    live "/integrations", IntegrationsLive
  end
end
