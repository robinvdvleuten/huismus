defmodule HuismusWeb.Router do
  use HuismusWeb, :router

  import HuismusWeb.Auth, only: [require_auth: 2]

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

    get "/login", SessionController, :new
    post "/login", SessionController, :create
    delete "/logout", SessionController, :delete
  end

  scope "/", HuismusWeb do
    pipe_through [:browser, :require_auth]

    post "/settings/backup", BackupController, :create

    live_session :authenticated,
      on_mount: [{HuismusWeb.Auth, :require_auth}, {HuismusWeb.AlarmNav, :default}] do
      live "/", HomeLive
      live "/devices/:id", DeviceLive
      live "/areas/:id", AreaLive
      live "/rules", RulesLive
      live "/rules/new", RuleLive
      live "/rules/:id", RuleLive
      live "/integrations", IntegrationsLive
      live "/settings", SettingsLive
    end
  end

  # Other scopes may use custom stacks.
  # scope "/api", HuismusWeb do
  #   pipe_through :api
  # end
end
