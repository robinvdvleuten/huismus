defmodule HuismusWeb.RuleDraft.Setting do
  @moduledoc "One device capability target inside a rule line or otherwise."
  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  embedded_schema do
    field :of, :string, default: ""
    field :value, :string, default: ""
  end

  def new(id, of \\ "", value \\ ""), do: %__MODULE__{id: id, of: of, value: value}

  def changeset(setting, params) do
    cast(setting, params, [:id, :of, :value], empty_values: [])
  end
end
