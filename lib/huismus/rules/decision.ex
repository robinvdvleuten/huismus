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

  alias Huismus.Rules.{Engine, Rule}

  schema "device_decisions" do
    field :device_id, :string
    field :at, :utc_datetime
    field :rule_id, :integer
    field :line, :string
    field :set, :map
    field :values, :map
    field :result, :string
  end

  @doc """
  What `Huismus.Rules.Engine` decided on a device, with the `rules`, `memory`
  and `world` of `Huismus.Rules.Engine.decide/3`.
  """
  def new(device_id, rules, memory, world) do
    wanted = memory.devices[device_id]
    {rule_id, line} = wanted.by || {nil, nil}
    known = Engine.known(world, memory).values

    values =
      for {_rule_id, rule} <- rules,
          line <- rule.lines,
          is_map_key(line.set, device_id),
          {id, key} = of <- Rule.reads(line.if),
          reduce: %{},
          do: (values -> put_in(values, [Access.key(id, %{}), key], known[of]))

    %__MODULE__{
      device_id: device_id,
      at: DateTime.truncate(world.at, :second),
      rule_id: rule_id,
      line: if(line != :otherwise, do: line),
      set: wanted.set,
      values: values,
      result: if(wanted.done, do: "left")
    }
  end

  @doc "Builds a decision record for a triggered `when` rule action."
  def new_when(device_id, rule_id, set, values, at, result \\ nil) do
    %__MODULE__{
      device_id: device_id,
      at: DateTime.truncate(at, :second),
      rule_id: rule_id,
      line: "when",
      set: set,
      values: values,
      result: result
    }
  end

  @doc "What decided, as `Huismus.Rules.Engine` names it."
  def by(%__MODULE__{rule_id: nil}), do: nil
  def by(%__MODULE__{} = decision), do: {decision.rule_id, decision.line || :otherwise}
end
