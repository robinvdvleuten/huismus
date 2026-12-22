defmodule Huismus.Rules.SavedRule do
  @moduledoc """
  A rule as the user saved it. `rule` is the decoded JSON that
  `Huismus.Rules.Rule` reads. It stays as it is when this version cannot read
  it, as a later version may have written it. `memory` is what
  `Huismus.Rules.Engine` remembers of it, and nil makes it start afresh.
  """
  use Ecto.Schema

  schema "rules" do
    field :enabled, :boolean, default: true
    field :rule, :map
    field :memory, :binary
  end
end
