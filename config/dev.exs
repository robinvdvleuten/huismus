import Config

config :huismus, HuismusWeb.Endpoint,
  # Binding to loopback ipv4 address prevents access from other machines.
  # Change to `ip: {0, 0, 0, 0}` to allow access from other machines.
  http: [ip: {127, 0, 0, 1}],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: "Dj26SROBPkQ0N/CHZ+bCLNDO0aKXojdEux8qiEHzcOHiQPHKqf/vLdNGmZuiUIld",
  watchers: [
    esbuild: {Esbuild, :install_and_run, [:huismus, ~w(--sourcemap=inline --watch)]},
    tailwind: {Tailwind, :install_and_run, [:huismus, ~w(--watch)]}
  ]

# Enable dev routes for dashboard and mailbox
config :huismus, dev_routes: true

config :logger, :default_formatter, format: "[$level] $message\n"

# Set a higher stacktrace during development. Avoid configuring such
# in production as building large stacktraces may be expensive.
config :phoenix, :stacktrace_depth, 20

# Initialize plugs at runtime for faster development compilation
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  # Include debug annotations and locations in rendered markup.
  # Changing this configuration will require mix clean and a full recompile.
  debug_heex_annotations: true,
  debug_attributes: true,
  # Enable helpful, but potentially expensive runtime checks
  enable_expensive_runtime_checks: true
