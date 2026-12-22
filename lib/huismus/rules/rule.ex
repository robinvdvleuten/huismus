defmodule Huismus.Rules.Rule do
  @moduledoc """
  A rule that keeps a device as wanted while conditions hold. The first of
  its lines that holds wins; `otherwise` is for when none does, and without
  it the device is then left as it is.

      {
        "version": 1,
        "kind": "while",
        "target": {"device": "d1", "keys": ["fan_speed"]},
        "lines": [
          {
            "id": "a",
            "if": {"above": {"of": ["d2", "humidity"], "than": 0.7, "margin": 0.1}},
            "set": {"fan_speed": 0.8}
          }
        ],
        "otherwise": {"fan_speed": 0.2}
      }

  A line sets every key of the target, as they go to the device in one
  command. Its `id` stays the same when lines are added or moved, because
  what `Huismus.Rules.Engine` remembers belongs to the line. The conditions:

    * `above` and `below`: `than` is a number, or another capability `of`
      with a number `plus` added. Once it holds, it does until the value is
      `margin` past the threshold on the other side.
    * `is`: `of` has this `value`, a boolean or a string.
    * `between`: the clock is `from` "23:00" until `to` "07:00".
    * `lasts`: the condition in `if` has held for `minutes`.
    * `all` and `any` of a list of conditions.

  The format is closed: a rule with a part this version does not know is an
  error as a whole, never a rule without that part.
  """

  @enforce_keys [:device, :keys, :lines, :otherwise]
  defstruct @enforce_keys

  @doc "Reads a rule from decoded JSON."
  def parse(%{"version" => 1, "kind" => "while"} = rule) do
    with :ok <- only(rule, ~w(version kind target lines otherwise)),
         {:ok, device, keys} <- target(rule["target"]),
         {:ok, lines} <- each(rule["lines"], &line(&1, device, keys)),
         :ok <- unique_ids(lines),
         {:ok, otherwise} <- otherwise(rule["otherwise"], keys) do
      {:ok, %__MODULE__{device: device, keys: keys, lines: lines, otherwise: otherwise}}
    end
  end

  def parse(%{"version" => version, "kind" => kind}), do: {:error, {:unknown, {kind, version}}}
  def parse(_rule), do: {:error, {:invalid, "rule"}}

  @doc "The capabilities the conditions of `rule` read, as `{device_id, key}`."
  def reads(%__MODULE__{lines: lines}),
    do: lines |> Enum.flat_map(&capabilities(&1.if)) |> Enum.uniq()

  defp target(%{"device" => device, "keys" => [_ | _] = keys} = target)
       when is_binary(device) and map_size(target) == 2 do
    if Enum.all?(keys, &is_binary/1) and Enum.uniq(keys) == keys,
      do: {:ok, device, keys},
      else: {:error, {:invalid, "target"}}
  end

  defp target(_target), do: {:error, {:invalid, "target"}}

  defp line(%{"id" => id, "if" => condition, "set" => set} = line, device, keys)
       when is_binary(id) do
    with :ok <- only(line, ~w(id if set)),
         :ok <- sets(set, keys),
         {:ok, condition} <- condition(condition),
         :ok <- not_on_target(condition, device, keys),
         do: {:ok, %{id: id, if: condition, set: set}}
  end

  defp line(_line, _device, _keys), do: {:error, {:invalid, "line"}}

  defp otherwise(nil, _keys), do: {:ok, nil}
  defp otherwise(set, keys), do: with(:ok <- sets(set, keys), do: {:ok, set})

  defp sets(%{} = set, keys) do
    if Enum.sort(Map.keys(set)) == Enum.sort(keys) and nil not in Map.values(set),
      do: :ok,
      else: {:error, {:invalid, "set"}}
  end

  defp sets(_set, _keys), do: {:error, {:invalid, "set"}}

  defp unique_ids(lines) do
    if Enum.uniq_by(lines, & &1.id) == lines, do: :ok, else: {:error, {:invalid, "id"}}
  end

  defp condition(%{} = condition) when map_size(condition) == 1 do
    [{name, arg}] = Map.to_list(condition)
    condition(name, arg)
  end

  defp condition(_condition), do: {:error, {:invalid, "if"}}

  defp condition(name, %{"of" => of, "than" => than, "margin" => margin} = arg)
       when name in ["above", "below"] and map_size(arg) == 3 and is_number(margin) and
              margin >= 0 do
    with {:ok, of} <- capability(of), {:ok, than} <- than(than) do
      {:ok, {if(name == "above", do: :above, else: :below), of, than, margin}}
    end
  end

  defp condition("is", %{"of" => of, "value" => value} = arg)
       when map_size(arg) == 2 and (is_boolean(value) or is_binary(value)),
       do: with({:ok, of} <- capability(of), do: {:ok, {:is, of, value}})

  defp condition("between", %{"from" => from, "to" => to} = arg)
       when map_size(arg) == 2 and is_binary(from) and is_binary(to) and from != to do
    with {:ok, from} <- Time.from_iso8601(from <> ":00"),
         {:ok, to} <- Time.from_iso8601(to <> ":00") do
      {:ok, {:between, from, to}}
    else
      _ -> {:error, {:invalid, "between"}}
    end
  end

  defp condition("lasts", %{"minutes" => minutes, "if" => condition} = arg)
       when map_size(arg) == 2 and is_integer(minutes) and minutes > 0,
       do: with({:ok, condition} <- condition(condition), do: {:ok, {:lasts, minutes, condition}})

  # An empty list would always hold, or never.
  defp condition("all", [_ | _] = conditions),
    do: with({:ok, conditions} <- each(conditions, &condition/1), do: {:ok, {:all, conditions}})

  defp condition("any", [_ | _] = conditions),
    do: with({:ok, conditions} <- each(conditions, &condition/1), do: {:ok, {:any, conditions}})

  defp condition(name, _arg) when name in ~w(above below is between lasts all any),
    do: {:error, {:invalid, name}}

  defp condition(name, _arg), do: {:error, {:unknown, name}}

  defp than(number) when is_number(number), do: {:ok, number}

  defp than(%{"of" => of, "plus" => plus} = than) when map_size(than) == 2 and is_number(plus),
    do: with({:ok, of} <- capability(of), do: {:ok, {of, plus}})

  defp than(_than), do: {:error, {:invalid, "than"}}

  defp capability([device, key]) when is_binary(device) and is_binary(key),
    do: {:ok, {device, key}}

  defp capability(_of), do: {:error, {:invalid, "of"}}

  # Setting the device would change the condition that set it.
  defp not_on_target(condition, device, keys) do
    if Enum.any?(capabilities(condition), fn {d, key} -> d == device and key in keys end),
      do: {:error, :reads_its_target},
      else: :ok
  end

  defp capabilities({name, of, {than, _plus}, _margin}) when name in [:above, :below],
    do: [of, than]

  defp capabilities({name, of, _than, _margin}) when name in [:above, :below], do: [of]
  defp capabilities({:is, of, _value}), do: [of]
  defp capabilities({:between, _from, _to}), do: []
  defp capabilities({:lasts, _minutes, condition}), do: capabilities(condition)

  defp capabilities({name, conditions}) when name in [:all, :any],
    do: Enum.flat_map(conditions, &capabilities/1)

  defp only(map, keys) do
    case Map.keys(map) -- keys do
      [] -> :ok
      [key | _] -> {:error, {:unknown, key}}
    end
  end

  defp each(list, fun) when is_list(list) do
    result =
      Enum.reduce_while(list, [], fn item, acc ->
        case fun.(item) do
          {:ok, value} -> {:cont, [value | acc]}
          error -> {:halt, error}
        end
      end)

    if is_list(result), do: {:ok, Enum.reverse(result)}, else: result
  end

  defp each(_not_a_list, _fun), do: {:error, {:invalid, "lines"}}
end
