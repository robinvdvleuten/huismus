defmodule Huismus.Integration.Entry do
  @moduledoc """
  Persisted configuration for a built-in integration entry (such as
  `"mqtt_broker"`, `"mqtt"`, or `"itho"`).

  `config` is redacted so broker credentials stay out of logs and inspect
  output.
  """
  use Ecto.Schema

  @primary_key {:id, :string, autogenerate: false}
  schema "integration_entries" do
    field :integration, :string
    field :enabled, :boolean, default: true
    field :config, :map, default: %{}, redact: true

    timestamps(type: :utc_datetime)
  end
end
