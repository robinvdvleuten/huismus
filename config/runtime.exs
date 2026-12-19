import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/huismus start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :huismus, HuismusWeb.Endpoint, server: true
end

# The MQTT broker the Itho add-on connects to, see README.md.
if config_env() == :test do
  config :huismus, mqtt_port: 18_830, mqtt_username: "itho", mqtt_password: "test"
else
  config :huismus,
    mqtt_port: String.to_integer(System.get_env("MQTT_PORT", "1883")),
    mqtt_username: System.fetch_env!("MQTT_USERNAME"),
    mqtt_password: System.fetch_env!("MQTT_PASSWORD")
end

# Where Huismus keeps its Matter fabric. It holds private keys, so it lives
# outside the repository; back it up, see README.md.
if config_env() == :test do
  config :huismus,
    data_dir: Path.join(System.tmp_dir!(), "huismus-test-#{System.unique_integer([:positive])}"),
    # The fake responder of the tests; see test/support/fake_mdns.ex.
    mdns: {{127, 0, 0, 1}, 15_353}
else
  config :huismus,
    data_dir: System.get_env("HUISMUS_DATA_DIR", :filename.basedir(:user_data, "huismus"))
end

config :huismus, HuismusWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# The page has no login, so in development it listens on this computer
# only, unless LISTEN_ADDRESS names another address, such as 0.0.0.0 for the
# home network; see README.md.
if address = System.get_env("LISTEN_ADDRESS") do
  case :inet.parse_address(String.to_charlist(address)) do
    {:ok, ip} -> config :huismus, HuismusWeb.Endpoint, http: [ip: ip]
    {:error, :einval} -> raise "LISTEN_ADDRESS is not an IP address: #{inspect(address)}"
  end
end

if config_env() == :dev do
  config :huismus, HuismusWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$",
        ~r"lib/huismus_web/router\.ex$",
        ~r"lib/huismus_web/(controllers|live|components)/.*\.(ex|heex)$"
      ]
    ]
end

if config_env() == :prod do
  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :huismus, HuismusWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base
end
