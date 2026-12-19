import Config

config :huismus, HuismusWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "cepBxlfwHZimDuE/uFYZHJM78RMwibSlKxG5KcKOlcdIzURwOmyTo9dSE55cyrq/",
  server: false

config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  enable_expensive_runtime_checks: true

config :phoenix,
  sort_verified_routes_query_params: true
