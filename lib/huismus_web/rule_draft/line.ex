defmodule HuismusWeb.RuleDraft.Line do
  @moduledoc "One line of a rule draft: its conditions and the device settings it applies."
  use Ecto.Schema

  import Ecto.Changeset

  alias HuismusWeb.RuleDraft.{Condition, Setting}

  @primary_key {:id, :string, autogenerate: false}
  embedded_schema do
    field :match, :string, default: "all"
    embeds_many :settings, Setting, on_replace: :delete
    embeds_many :conditions, Condition, on_replace: :delete
  end

  def new(id, settings, conditions, match \\ "all") do
    %__MODULE__{id: id, match: match, settings: settings, conditions: conditions}
  end

  def changeset(line, params) do
    line
    |> cast(params, [:id, :match], empty_values: [])
    |> cast_embed(:settings, with: &Setting.changeset/2)
    |> cast_embed(:conditions, with: &Condition.changeset/2)
  end
end
