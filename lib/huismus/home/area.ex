defmodule Huismus.Home.Area do
  @moduledoc "A place the user puts devices in, inside or outside: a bathroom, a garden."
  use Ecto.Schema

  import Ecto.Changeset

  schema "areas" do
    field :name, :string
  end

  def changeset(area, name) do
    area
    |> cast(%{name: name}, [:name])
    |> update_change(:name, &(&1 && String.trim(&1)))
    |> validate_required([:name])
    |> validate_length(:name, max: 100)
    |> unique_constraint(:name)
  end
end
