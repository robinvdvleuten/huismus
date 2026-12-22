defmodule Huismus.Repo.Migrations.CreateDevices do
  use Ecto.Migration

  def change do
    create table(:devices, primary_key: false) do
      add :id, :string, primary_key: true
      add :entry, :string, null: false
      add :uid, :string, null: false
    end

    create unique_index(:devices, [:entry, :uid])
  end
end
