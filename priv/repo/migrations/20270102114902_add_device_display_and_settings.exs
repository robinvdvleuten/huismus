defmodule Huismus.Repo.Migrations.AddDeviceDisplayAndSettings do
  use Ecto.Migration

  def change do
    alter table(:devices) do
      add :hidden, :boolean, null: false, default: false
      add :capabilities_config, :map, null: false, default: %{}
    end

    create table(:settings, primary_key: false) do
      add :id, :integer, primary_key: true
      add :time_zone, :string
      add :latitude, :float
      add :longitude, :float

      timestamps(type: :utc_datetime)
    end
  end
end
