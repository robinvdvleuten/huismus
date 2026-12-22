defmodule Huismus.Repo.Migrations.CreateRules do
  use Ecto.Migration

  def change do
    create table(:rules) do
      add :enabled, :boolean, null: false, default: true
      add :rule, :map, null: false
      add :memory, :binary
    end

    create table(:rule_decisions) do
      add :rule_id, references(:rules, on_delete: :delete_all), null: false
      add :at, :utc_datetime, null: false
      add :line, :string
      add :set, :map
      add :lines, :map, null: false
      add :values, :map, null: false
      add :result, :string
    end

    create index(:rule_decisions, [:rule_id])
  end
end
