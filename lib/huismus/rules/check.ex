defmodule Huismus.Rules.Check do
  @moduledoc """
  Checks a rule against the devices there are and the other rules, when it is
  saved. A saved rule is not checked again: a device that is gone may return.
  """

  alias Huismus.Home.Kind
  alias Huismus.Rules.Rule

  @doc "Whether `rule` can be saved next to `others`."
  def check(%Rule{} = rule, devices, others) do
    kinds =
      for device <- devices,
          capability <- device.capabilities,
          into: %{},
          do: {{device.id, capability.key}, capability.kind}

    with :ok <- all(sets(rule), &set(&1, rule, kinds)),
         :ok <- all(rule.lines, &condition(&1.if, kinds)),
         :ok <- not_taken(rule, others),
         do: no_circle(rule, others)
  end

  defp sets(rule), do: Enum.map(rule.lines, & &1.set) ++ List.wrap(rule.otherwise)

  defp set(set, rule, kinds) do
    all(set, fn {key, value} ->
      with {:ok, kind} <- kind({rule.device, key}, kinds) do
        if kind.settable, do: Kind.check(kind, value), else: {:error, :not_settable}
      end
    end)
  end

  defp condition({name, of, than, margin}, kinds) when name in [:above, :below] do
    with {:ok, kind} <- number(of, kinds), :ok <- than(than, kind, kinds) do
      # A measurement moves all the time, so it would switch all the time.
      if kind.state_class == :measurement and margin == 0, do: {:error, :no_margin}, else: :ok
    end
  end

  defp condition({:is, of, value}, kinds),
    do: with({:ok, kind} <- kind(of, kinds), do: Kind.check(kind, value))

  defp condition({:between, _from, _to}, _kinds), do: :ok
  defp condition({:lasts, _minutes, condition}, kinds), do: condition(condition, kinds)

  defp condition({name, conditions}, kinds) when name in [:all, :any],
    do: all(conditions, &condition(&1, kinds))

  defp than({of, _plus}, %{unit: unit}, kinds) do
    case number(of, kinds) do
      {:ok, %{unit: ^unit}} -> :ok
      {:ok, _kind} -> {:error, :other_unit}
      error -> error
    end
  end

  defp than(_number, _kind, _kinds), do: :ok

  defp number(of, kinds) do
    case kind(of, kinds) do
      {:ok, %{type: :number} = kind} -> {:ok, kind}
      {:ok, _kind} -> {:error, :not_a_number}
      error -> error
    end
  end

  defp kind(of, kinds) do
    with :error <- Map.fetch(kinds, of), do: {:error, {:unknown_capability, of}}
  end

  # Within a rule the order decides; between rules nothing would.
  defp not_taken(rule, others) do
    if Enum.any?(others, fn other -> Enum.any?(targets(other), &(&1 in targets(rule))) end),
      do: {:error, :target_taken},
      else: :ok
  end

  # Rules that react to each other's settings could switch forever.
  defp no_circle(rule, others),
    do: if(reaches?(targets(rule), rule, others), do: {:error, :circle}, else: :ok)

  defp reaches?(targets, rule, others) do
    {next, rest} = Enum.split_with(others, fn o -> Enum.any?(Rule.reads(o), &(&1 in targets)) end)
    reached = Enum.flat_map(next, &targets/1)

    Enum.any?(Rule.reads(rule), &(&1 in reached)) or
      (next != [] and reaches?(reached, rule, rest))
  end

  defp targets(rule), do: Enum.map(rule.keys, &{rule.device, &1})

  defp all(items, fun), do: Enum.find_value(items, :ok, &with(:ok <- fun.(&1), do: nil))
end
