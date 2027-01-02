defmodule Huismus.Rules.Check do
  @moduledoc """
  Checks a rule against the devices there are and the other rules, when it is
  saved. Rules may set the same device, as their order decides. A saved rule is
  not checked again: a device that is gone may return.

  Returns `:ok` or `{:error, [{path, reason}, ...]}` where `path` pinpoints
  where each error occurred (such as `[:line, line_id, :if]`,
  `[:line, line_id, :set, {device_id, key}]`, `[:otherwise, {device_id, key}]`,
  or `[:line, line_id]` / `[:rule]`).
  """

  alias Huismus.Home.Kind
  alias Huismus.Rules.Rule

  @doc "Whether `rule` can be saved next to `others`."
  def check(%Rule{kind: :while} = rule, devices, others) do
    kinds = kinds_map(devices)

    errors =
      check_lines(rule.lines, kinds) ++
        check_set(rule.otherwise, [:otherwise], kinds) ++
        check_circles(rule, others)

    case errors do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  def check(%Rule{kind: :when} = rule, devices, _others) do
    kinds = kinds_map(devices)

    errors =
      check_trigger(rule.on, kinds) ++
        check_guard(rule.if, kinds) ++
        check_actions(rule.do, [:do], kinds)

    case errors do
      [] -> :ok
      errors -> {:error, errors}
    end
  end

  defp kinds_map(devices) do
    for device <- devices,
        capability <- device.capabilities,
        into: %{},
        do: {{device.id, capability.key}, capability.kind}
  end

  defp check_trigger({of, event}, kinds) do
    case kind(of, kinds) do
      {:ok, %{type: :event} = kind} ->
        case Kind.check(kind, event) do
          :ok -> []
          {:error, reason} -> [{[:on], reason}]
        end

      {:ok, _kind} ->
        [{[:on], :not_an_event}]

      {:error, reason} ->
        [{[:on], reason}]
    end
  end

  defp check_guard(nil, _kinds), do: []

  defp check_guard(condition, kinds) do
    check_condition(condition, [:if], kinds) ++ check_no_lasts(condition, [:if])
  end

  defp check_no_lasts({:lasts, _minutes, _cond}, path), do: [{path, :not_in_when}]

  defp check_no_lasts({name, conditions}, path) when name in [:all, :any] do
    conditions
    |> Enum.with_index()
    |> Enum.flat_map(fn {cond_item, index} -> check_no_lasts(cond_item, path ++ [index]) end)
  end

  defp check_no_lasts(_condition, _path), do: []

  defp check_actions(actions, base_path, kinds) do
    for {of, value} <- settings(actions),
        {:error, reason} <- [check_action(of, value, kinds)],
        do: {base_path ++ [of], reason}
  end

  defp check_action(of, :toggle, kinds) do
    case kind(of, kinds) do
      {:ok, %{settable: false}} -> {:error, :not_settable}
      {:ok, %{type: :boolean}} -> :ok
      {:ok, _kind} -> {:error, :not_toggleable}
      error -> error
    end
  end

  defp check_action(of, value, kinds), do: check_setting(of, value, kinds)

  defp check_lines(lines, kinds) do
    Enum.flat_map(lines, fn line ->
      check_set(line.set, [:line, line.id, :set], kinds) ++
        check_condition(line.if, [:line, line.id, :if], kinds)
    end)
  end

  defp check_set(set, base_path, kinds) do
    for {of, value} <- settings(set),
        {:error, reason} <- [check_setting(of, value, kinds)],
        do: {base_path ++ [of], reason}
  end

  defp check_setting(of, value, kinds) do
    with {:ok, kind} <- kind(of, kinds), do: Kind.check_command(kind, value)
  end

  defp settings(set),
    do: for({device, values} <- set, {key, value} <- values, do: {{device, key}, value})

  defp check_condition({name, of, than, margin}, path, kinds) when name in [:above, :below] do
    case number(of, kinds) do
      {:ok, kind} ->
        than_errors =
          case than(than, kind, kinds) do
            :ok -> []
            {:error, reason} -> [{path, reason}]
          end

        # A measurement moves all the time, so it would switch all the time.
        margin_errors =
          if kind.state_class == :measurement and margin == 0,
            do: [{path, :no_margin}],
            else: []

        than_errors ++ margin_errors

      {:error, reason} ->
        [{path, reason}]
    end
  end

  defp check_condition({:is, of, value}, path, kinds) do
    case kind(of, kinds) do
      {:ok, %{type: :event}} ->
        [{path, :not_a_state}]

      {:ok, kind} ->
        case Kind.check(kind, value) do
          :ok -> []
          {:error, reason} -> [{path, reason}]
        end

      {:error, reason} ->
        [{path, reason}]
    end
  end

  defp check_condition({:between, from, to}, path, _kinds) do
    sun? = match?({:sun, _, _}, from) or match?({:sun, _, _}, to)

    if sun? and Huismus.Clock.location() == nil,
      do: [{path, :no_location}],
      else: []
  end

  defp check_condition({:days, _days}, _path, _kinds), do: []

  defp check_condition({:lasts, _minutes, condition}, path, kinds),
    do: check_condition(condition, path, kinds)

  defp check_condition({name, conditions}, path, kinds) when name in [:all, :any] do
    conditions
    |> Enum.with_index()
    |> Enum.flat_map(fn {cond_item, index} ->
      check_condition(cond_item, path ++ [index], kinds)
    end)
  end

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
  defp check_circles(rule, others) do
    leads_to =
      for r <- [rule | others],
          r.kind == :while,
          line <- r.lines,
          read <- Rule.reads(line.if) do
        {read, for({of, _value} <- settings(line.set), do: of)}
      end
      |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
      |> Map.new(fn {of, set} -> {of, Enum.concat(set)} end)

    cyclic =
      MapSet.new(for key <- Map.keys(leads_to), key in reached([key], [], leads_to), do: key)

    if MapSet.size(cyclic) == 0 do
      []
    else
      culprits =
        for line <- rule.lines,
            reads = Rule.reads(line.if),
            sets = for({of, _v} <- settings(line.set), do: of),
            Enum.any?(reads, &(&1 in cyclic)) and Enum.any?(sets, &(&1 in cyclic)),
            do: {[:line, line.id], :circle}

      if culprits == [], do: [{[:rule], :circle}], else: culprits
    end
  end

  defp reached([], reached, _leads_to), do: reached

  defp reached(from, reached, leads_to) do
    next = Enum.uniq(Enum.flat_map(from, &Map.get(leads_to, &1, []))) -- reached
    reached(next, next ++ reached, leads_to)
  end
end
