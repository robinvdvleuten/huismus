defmodule Huismus.Rules.SavedRule do
  @moduledoc """
  A rule as the user saved it. `rule` is the decoded JSON that
  `Huismus.Rules.Rule` reads. It stays as it is when this version cannot read
  it, as a later version may have written it. The rule with the lowest
  `position` comes first.
  """
  use Ecto.Schema

  schema "rules" do
    field :enabled, :boolean, default: true
    field :position, :integer
    field :rule, :map
  end
end
