defmodule Huismus.Rules.Decision do
  @moduledoc """
  One time the rules came to want something else of a device, to show why.
  The line of the rule decided. `line` is nil when it was the otherwise of
  the rule, and both are nil when nothing decided. `values` has what the
  lines for this device looked at, by device and key.

  `result` is nil until the device has it, or for good when another decision
  came first. Then it is "set", "already" when it had that value, "left" when
  there was nothing to set, "unconfirmed" when it never reported the value, or
  "refused".
  """
  use Ecto.Schema

  schema "device_decisions" do
    field :device_id, :string
    field :at, :utc_datetime
    field :rule_id, :integer
    field :line, :string
    field :set, :map
    field :values, :map
    field :result, :string
  end
end
