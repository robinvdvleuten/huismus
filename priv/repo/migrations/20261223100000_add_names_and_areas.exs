defmodule Huismus.Repo.Migrations.AddNamesAndAreas do
  use Ecto.Migration

  def change do
    create table(:areas) do
      add :name, :string, null: false
    end

    create unique_index(:areas, [:name])

    alter table(:devices) do
      add :name, :string
      add :area_id, references(:areas, on_delete: :nilify_all)
    end
  end
end
