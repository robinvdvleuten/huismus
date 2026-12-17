import Config

config :logger, level: :info

if config_env() == :test do
  config :huismus, mqtt_port: 18_830, mqtt_username: "itho", mqtt_password: "test"
else
  config :huismus,
    mqtt_port: String.to_integer(System.get_env("MQTT_PORT", "1883")),
    mqtt_username: System.fetch_env!("MQTT_USERNAME"),
    mqtt_password: System.fetch_env!("MQTT_PASSWORD")
end
