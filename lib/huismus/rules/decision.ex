defmodule Huismus.Rules.Decision do
  @moduledoc """
  One time a rule came to want something else, to show why. `line` won, or
  nil when none did. `lines` has the outcome of every line, "holds", "not" or
  "unknown", and `values` what the conditions read, by device and key.

  `result` is nil until the device has it, or for good when another decision
  came first. Then it is "set", "already" when it had that value, "left" when
  there was nothing to set, "unconfirmed" when it never reported the value, or
  "refused".
  """
  use Ecto.Schema

  schema "rule_decisions" do
    field :rule_id, :id
    field :at, :utc_datetime
    field :line, :string
    field :set, :map
    field :lines, :map
    field :values, :map
    field :result, :string
  end
end
