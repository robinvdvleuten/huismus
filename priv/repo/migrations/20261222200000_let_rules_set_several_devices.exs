defmodule Huismus.Repo.Migrations.LetRulesSetSeveralDevices do
  use Ecto.Migration

  # `rules.memory` and `rule_decisions` are no longer used. They stay for now,
  # so that the version before this one still starts on this database.
  def change do
    alter table(:rules) do
      add :position, :integer, null: false, default: 0
    end

    create table(:rule_memory) do
      add :memory, :binary, null: false
    end

    create table(:device_decisions) do
      add :device_id, :string, null: false
      add :at, :utc_datetime, null: false
      add :rule_id, :integer
      add :line, :string
      add :set, :map
      add :values, :map, null: false
      add :result, :string
    end

    create index(:device_decisions, [:device_id])
  end
end
