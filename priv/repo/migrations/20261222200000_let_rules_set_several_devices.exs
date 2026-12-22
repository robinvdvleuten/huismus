defmodule Huismus.Repo.Migrations.LetRulesSetSeveralDevices do
  use Ecto.Migration

  # `rules.memory` and `rule_decisions` are no longer used. They stay for now,
  # so that the version before this one still starts on this database.
  def up do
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
    flush()

    for [id, json] <- repo().query!("SELECT id, rule FROM rules", [], log: false).rows do
      repo().query!("UPDATE rules SET position = ?, rule = ? WHERE id = ?", [
        id,
        json |> JSON.decode!() |> convert() |> JSON.encode!(),
        id
      ])
    end
  end

  def down, do: raise(Ecto.MigrationError, "rules for several devices do not fit the old format")

  @doc false
  # A rule had one device, for all of its lines.
  def convert(%{"version" => 1, "kind" => "while", "target" => %{"device" => device}} = rule) do
    lines = Enum.map(rule["lines"], &Map.update!(&1, "set", fn set -> %{device => set} end))
    converted = %{"version" => 2, "kind" => "while", "lines" => lines}

    if rule["otherwise"],
      do: Map.put(converted, "otherwise", %{device => rule["otherwise"]}),
      else: converted
  end

  def convert(rule), do: rule
end
