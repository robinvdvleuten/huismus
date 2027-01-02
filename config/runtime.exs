import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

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

# The shared MQTT broker used by the Itho add-on and MQTT Discovery
# (Zigbee2MQTT, Tasmota, Shelly, ESPHome), see README.md. Without a login
# for it, Huismus runs without MQTT integrations.
if config_env() == :test do
  config :huismus, mqtt_port: 18_830, mqtt_username: "itho", mqtt_password: "test"
else
  # compose.yaml passes them empty when unset.
  case {System.get_env("MQTT_USERNAME", ""), System.get_env("MQTT_PASSWORD", "")} do
    {"", ""} ->
      :ok

    {username, password} when username != "" and password != "" ->
      config :huismus,
        mqtt_port: String.to_integer(System.get_env("MQTT_PORT", "1883")),
        mqtt_username: username,
        mqtt_password: password

    _one_of_them ->
      raise "set both MQTT_USERNAME and MQTT_PASSWORD, or neither to run without the Itho"
  end
end

if config_env() == :test do
  # The fake responder of the tests; see test/support/fake_mdns.ex.
  config :huismus, mdns: {{127, 0, 0, 1}, 15_353}
else
  # Where Huismus keeps its database. It holds Matter's private keys, so it
  # lives outside the repository; back it up, see README.md.
  data_dir = System.get_env("HUISMUS_DATA_DIR", :filename.basedir(:user_data, "huismus"))
  config :huismus, Huismus.Repo, database: Path.join(data_dir, "huismus.db")

  # The network interface the Matter bridge announces itself on, such as en0,
  # when the one it picks is wrong. compose.yaml passes it empty when unset.
  interface =
    case System.get_env("HUISMUS_INTERFACE", "") do
      "" -> nil
      name -> name
    end

  config :huismus, data_dir: data_dir, interface: interface
end

config :huismus, HuismusWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

if tz = System.get_env("TZ") do
  if tz != "", do: config(:huismus, time_zone: tz)
end

# Optional coordinates for sunrise/sunset rule conditions.
case {System.get_env("HUISMUS_LATITUDE", ""), System.get_env("HUISMUS_LONGITUDE", "")} do
  {"", ""} ->
    :ok

  {lat_str, lon_str} when lat_str != "" and lon_str != "" ->
    with {lat, ""} when lat >= -90 and lat <= 90 <- Float.parse(lat_str),
         {lon, ""} when lon >= -180 and lon <= 180 <- Float.parse(lon_str) do
      config :huismus, location: {lat, lon}
    else
      _ ->
        raise "HUISMUS_LATITUDE (-90..90) and HUISMUS_LONGITUDE (-180..180) must be valid numbers"
    end

  _one_of_them ->
    raise "set both HUISMUS_LATITUDE and HUISMUS_LONGITUDE, or neither"
end

if config_env() != :test do
  if password = System.get_env("HUISMUS_PASSWORD") do
    if password != "", do: config(:huismus, password: password)
  end
end

if config_env() == :dev do
  # Reload browser tabs when matching files change.
  config :huismus, HuismusWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$",
        # Gettext translations
        ~r"priv/gettext/.*\.po$",
        # Router, Controllers, LiveViews and LiveComponents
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

  # The name or address the page is opened at, such as the NAS's; LiveView
  # refuses a page opened at another one.
  host =
    System.get_env("PHX_HOST") ||
      raise """
      environment variable PHX_HOST is missing.
      Set it to the name or address you open Huismus at, such as 192.168.1.10.
      """

  port = String.to_integer(System.get_env("PORT", "4000"))

  config :huismus, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :huismus, HuismusWeb.Endpoint,
    url: [host: host, port: port, scheme: "http"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :huismus, HuismusWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :huismus, HuismusWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
