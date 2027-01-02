defmodule Huismus.Repo.Migrations.CreateIntegrationEntries do
  use Ecto.Migration

  def change do
    create table(:integration_entries, primary_key: false) do
      add :id, :string, primary_key: true
      add :integration, :string, null: false
      add :enabled, :boolean, null: false, default: true
      add :config, :map, null: false, default: %{}

      timestamps(type: :utc_datetime)
    end
  end
end
