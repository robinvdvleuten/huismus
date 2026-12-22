defmodule Huismus.Repo.Migrations.CreateMatterStorage do
  use Ecto.Migration

  def up do
    create table(:matter_storage, primary_key: false) do
      add :key, :string, primary_key: true
      add :value, :binary, null: false
    end

    flush()

    if data_dir = Application.get_env(:huismus, :data_dir),
      do: Huismus.Matter.Storage.import_files(data_dir)
  end

  def down do
    drop table(:matter_storage)
  end
end
