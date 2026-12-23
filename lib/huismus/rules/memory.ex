defmodule Huismus.Rules.Memory do
  @moduledoc """
  What `Huismus.Rules.Engine` remembers, for all rules together, so that it is
  never half written. There is one row, and only `Huismus.Rules` reads and
  writes it.
  """
  use Ecto.Schema

  schema "rule_memory" do
    field :memory, :binary
  end
end
