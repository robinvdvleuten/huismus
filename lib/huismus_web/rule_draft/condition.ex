defmodule HuismusWeb.RuleDraft.Condition do
  @moduledoc "One condition inside a rule line, kept in display units as typed."
  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:id, :string, autogenerate: false}
  embedded_schema do
    field :of, :string, default: ""
    field :compare, :string, default: "above"
    field :other, :string, default: ""
    field :than, :string, default: ""
    field :until, :string, default: ""
    field :value, :string, default: ""
    field :from, :string, default: ""
    field :from_kind, :string, default: "clock"
    field :from_offset, :string, default: "0"
    field :to, :string, default: ""
    field :to_kind, :string, default: "clock"
    field :to_offset, :string, default: "0"
    field :days, {:array, :string}, default: []
    field :minutes, :string, default: ""
  end

  def new(id, attrs \\ %{}), do: struct!(__MODULE__, Map.put(attrs, :id, id))

  def changeset(condition, params) do
    cast(
      condition,
      params,
      [
        :id,
        :of,
        :compare,
        :other,
        :than,
        :until,
        :value,
        :from,
        :from_kind,
        :from_offset,
        :to,
        :to_kind,
        :to_offset,
        :days,
        :minutes
      ],
      empty_values: []
    )
  end
end
