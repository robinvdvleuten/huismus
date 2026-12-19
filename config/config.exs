import Config

config :huismus,
  generators: [timestamp_type: :utc_datetime]

config :huismus, HuismusWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: HuismusWeb.ErrorHTML, json: HuismusWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Huismus.PubSub,
  live_view: [signing_salt: "P6ahLBsB"]

config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# The version is required.
config :esbuild,
  version: "0.25.4",
  huismus: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# The version is required.
config :tailwind,
  version: "4.3.3",
  huismus: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Keep Matter setup codes out of the logs, and so out of captures/.
config :phoenix, :filter_parameters, ["password", "setup_code"]

config :phoenix, :json_library, Jason

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
