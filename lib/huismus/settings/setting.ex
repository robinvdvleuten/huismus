defmodule Huismus.Settings.Setting do
  @moduledoc """
  Singleton row (`id: 1`) holding household settings configured in the web UI,
  such as time zone and coordinates for sunrise/sunset rules.
  """
  use Ecto.Schema

  @primary_key {:id, :integer, autogenerate: false}
  schema "settings" do
    field :time_zone, :string
    field :latitude, :float
    field :longitude, :float

    timestamps(type: :utc_datetime)
  end
end
