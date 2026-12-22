defmodule Huismus.Rules.Check do
  @moduledoc """
  Checks a rule against the devices there are and the other rules, when it is
  saved. Rules may set the same device, as their order decides. A saved rule is not checked again: a device that is gone may return.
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

    with :ok <- all([rule.otherwise | Enum.map(rule.lines, & &1.set)], &set(&1, kinds)),
         :ok <- all(rule.lines, &condition(&1.if, kinds)),
         do: no_circle([rule | others])
  end

  defp set(set, kinds) do
    all(settings(set), fn {of, value} ->
      with {:ok, kind} <- kind(of, kinds) do
        if kind.settable, do: Kind.check(kind, value), else: {:error, :not_settable}
      end
    end)
  end

  defp settings(set),
    do: for({device, values} <- set, {key, value} <- values, do: {{device, key}, value})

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

  # Lines that react to what each other sets, or to what they set themselves,
  # could switch forever.
  defp no_circle(rules) do
    leads_to =
      for rule <- rules, line <- rule.lines, read <- Rule.reads(line.if) do
        {read, for({of, _value} <- settings(line.set), do: of)}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {of, set} -> {of, Enum.concat(set)} end)

    if Enum.any?(Map.keys(leads_to), &(&1 in reached([&1], [], leads_to))),
      do: {:error, :circle},
      else: :ok
  end

  defp reached([], reached, _leads_to), do: reached

  defp reached(from, reached, leads_to) do
    next = Enum.uniq(Enum.flat_map(from, &Map.get(leads_to, &1, []))) -- reached
    reached(next, next ++ reached, leads_to)
  end

  defp all(items, fun), do: Enum.find_value(items, :ok, &with(:ok <- fun.(&1), do: nil))
end
