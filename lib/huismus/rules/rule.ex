defmodule Huismus.Rules.Rule do
  @moduledoc ~S"""
  A rule that either keeps devices as wanted while conditions hold (`"while"`),
  or triggers actions once when a discrete event occurs (`"when"`).

      {
        "version": 1,
        "kind": "while",
        "lines": [
          {
            "id": "a",
            "if": {"above": {"of": ["d2", "humidity"], "than": 0.7, "margin": 0.1}},
            "set": {"d1": {"fan_speed": 0.8}, "d3": {"position": 0}}
          }
        ],
        "otherwise": {"d1": {"fan_speed": 0.2}}
      }

      {
        "version": 1,
        "kind": "when",
        "on": {"of": ["d4", "button"], "event": "press"},
        "if": {"between": {"from": "18:00", "to": "23:00"}},
        "do": {"d5": {"on": {"toggle": true}}}
      }

  Each device follows the first line that holds and sets it, of all rules
  from the first to the last. `otherwise` is for the devices that no line of
  any rule sets now; without it they are then left as they are.

  What a line sets for a device goes to it in one command, and is never mixed
  with what another line sets for it: a brightness could turn on a lamp that
  is to be off. The `id` of a line stays the same when lines are added or
  moved, because what `Huismus.Rules.Engine` remembers belongs to the line.
  The conditions:

    * `above` and `below`: `than` is a number, or another capability `of`
      with a number `plus` added. Once it holds, it does until the value is
      `margin` past the threshold on the other side.
    * `is`: `of` has this `value`, a boolean or a string.
    * `between`: the clock is `from` `"23:00"` until `to` `"07:00"`, or a sun
      bound `%{"sun" => "sunrise" | "sunset", "offset" => -720..720}`.
    * `days`: today is one of `["mon", "tue", "wed", "thu", "fri", "sat", "sun"]`.
    * `lasts`: the condition in `if` has held for `minutes`.
    * `all` and `any` of a list of conditions.

  The format is closed: a rule with a part this version does not know is an
  error as a whole, never a rule without that part.
  """

  defstruct kind: :while, lines: [], otherwise: %{}, on: nil, if: nil, do: %{}

  @doc "Reads a rule from decoded JSON."
  def parse(%{"version" => 1, "kind" => "while"} = rule) do
    with :ok <- only(rule, ~w(version kind lines otherwise)),
         {:ok, lines} <- lines(rule["lines"]),
         :ok <- unique_ids(lines),
         {:ok, otherwise} <- otherwise(rule) do
      {:ok, %__MODULE__{kind: :while, lines: lines, otherwise: otherwise}}
    end
  end

  def parse(%{"version" => 1, "kind" => "when"} = rule) do
    with :ok <- only(rule, ~w(version kind on if do)),
         {:ok, on} <- trigger(rule["on"]),
         {:ok, guard} <- optional_condition(rule),
         {:ok, actions} <- actions(rule["do"]) do
      {:ok, %__MODULE__{kind: :when, on: on, if: guard, do: actions}}
    end
  end

  def parse(%{"version" => version, "kind" => kind}), do: {:error, {:unknown, {kind, version}}}
  def parse(_rule), do: {:error, {:invalid, "rule"}}

  @doc "The devices a rule sets, in the order in which it names them."
  def devices(%__MODULE__{kind: :while} = rule) do
    Enum.map(rule.lines, & &1.set)
    |> Enum.concat([rule.otherwise])
    |> Enum.flat_map(&(&1 |> Map.keys() |> Enum.sort()))
    |> Enum.uniq()
  end

  def devices(%__MODULE__{kind: :when, do: actions}),
    do: actions |> Map.keys() |> Enum.sort()

  @doc "All capabilities read by a rule's conditions or guard."
  def all_reads(%__MODULE__{kind: :while} = rule),
    do: Enum.flat_map(rule.lines, &reads(&1.if))

  def all_reads(%__MODULE__{kind: :when, if: nil}), do: []
  def all_reads(%__MODULE__{kind: :when, if: guard}), do: reads(guard)

  @doc "The trigger device id for a `when` rule, or `nil` for a `while` rule."
  def trigger_device(%__MODULE__{kind: :when, on: {{device_id, _key}, _event}}), do: device_id
  def trigger_device(%__MODULE__{}), do: nil

  @days ~w(mon tue wed thu fri sat sun)

  @doc "The canonical ordered list of weekday keys."
  def day_keys, do: @days

  @doc "The capabilities a condition reads, as `{device_id, key}`."
  def reads({name, of, {than, _plus}, _margin}) when name in [:above, :below],
    do: [of, than]

  def reads({name, of, _than, _margin}) when name in [:above, :below], do: [of]
  def reads({:is, of, _value}), do: [of]
  def reads({:between, _from, _to}), do: []
  def reads({:days, _days}), do: []
  def reads({:lasts, _minutes, condition}), do: reads(condition)

  def reads({name, conditions}) when name in [:all, :any],
    do: Enum.flat_map(conditions, &reads/1)

  @doc "Parses a single condition from decoded JSON."
  def parse_condition(json), do: condition(json)

  @doc "Encodes a parsed condition back to its canonical JSON map."
  def condition_to_json({name, {device, key}, than, margin}) when name in [:above, :below] do
    than_json =
      case than do
        {{other_device, other_key}, plus} ->
          %{"of" => [other_device, other_key], "plus" => plus}

        number ->
          number
      end

    %{Atom.to_string(name) => %{"of" => [device, key], "than" => than_json, "margin" => margin}}
  end

  def condition_to_json({:is, {device, key}, value}),
    do: %{"is" => %{"of" => [device, key], "value" => value}}

  def condition_to_json({:between, from, to}) do
    %{
      "between" => %{
        "from" => bound_to_json(from),
        "to" => bound_to_json(to)
      }
    }
  end

  def condition_to_json({:days, days}), do: %{"days" => days}

  def condition_to_json({:lasts, minutes, condition}),
    do: %{"lasts" => %{"minutes" => minutes, "if" => condition_to_json(condition)}}

  def condition_to_json({name, conditions}) when name in [:all, :any],
    do: %{Atom.to_string(name) => Enum.map(conditions, &condition_to_json/1)}

  defp bound_to_json(%Time{} = time), do: Calendar.strftime(time, "%H:%M")

  defp bound_to_json({:sun, event, offset}),
    do: %{"sun" => Atom.to_string(event), "offset" => offset}

  defp lines([_ | _] = lines), do: each(lines, &line/1)
  defp lines(_lines), do: {:error, {:invalid, "lines"}}

  defp line(%{"id" => id, "if" => condition, "set" => set} = line) when is_binary(id) do
    with :ok <- only(line, ~w(id if set)),
         :ok <- set(set, "set"),
         {:ok, condition} <- condition(condition),
         do: {:ok, %{id: id, if: condition, set: set}}
  end

  defp line(_line), do: {:error, {:invalid, "line"}}

  defp otherwise(%{"otherwise" => set}), do: with(:ok <- set(set, "otherwise"), do: {:ok, set})
  defp otherwise(_rule), do: {:ok, %{}}

  # An empty one would set nothing, and yet look as if it did.
  defp set(set, name) do
    valid? =
      is_map(set) and set != %{} and
        Enum.all?(set, fn {_device, values} ->
          is_map(values) and values != %{} and
            Enum.all?(values, fn {_key, value} ->
              is_number(value) or is_binary(value) or is_boolean(value)
            end)
        end)

    if valid?, do: :ok, else: {:error, {:invalid, name}}
  end

  defp trigger(%{"of" => of, "event" => event} = on)
       when map_size(on) == 2 and is_binary(event) do
    with {:ok, of} <- capability(of), do: {:ok, {of, event}}
  end

  defp trigger(_on), do: {:error, {:invalid, "on"}}

  defp optional_condition(%{"if" => guard}), do: condition(guard)
  defp optional_condition(_rule), do: {:ok, nil}

  defp actions(map) when is_map(map) and map != %{} do
    result =
      Enum.reduce_while(map, {:ok, %{}}, fn
        {device, values}, {:ok, acc}
        when is_binary(device) and is_map(values) and values != %{} ->
          case parse_device_actions(values) do
            {:ok, parsed} -> {:cont, {:ok, Map.put(acc, device, parsed)}}
            error -> {:halt, error}
          end

        _other, _acc ->
          {:halt, {:error, {:invalid, "do"}}}
      end)

    result
  end

  defp actions(_map), do: {:error, {:invalid, "do"}}

  defp parse_device_actions(values) do
    Enum.reduce_while(values, {:ok, %{}}, fn {key, value}, {:ok, acc} ->
      case parse_action_value(value) do
        {:ok, parsed} -> {:cont, {:ok, Map.put(acc, key, parsed)}}
        :error -> {:halt, {:error, {:invalid, "do"}}}
      end
    end)
  end

  defp parse_action_value(%{"toggle" => true} = map) when map_size(map) == 1, do: {:ok, :toggle}

  defp parse_action_value(value) when is_number(value) or is_binary(value) or is_boolean(value),
    do: {:ok, value}

  defp parse_action_value(_other), do: :error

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

  defp condition("between", %{"from" => from, "to" => to} = arg) when map_size(arg) == 2 do
    with {:ok, from} <- time_bound(from),
         {:ok, to} <- time_bound(to),
         true <- from != to do
      {:ok, {:between, from, to}}
    else
      _ -> {:error, {:invalid, "between"}}
    end
  end

  defp condition("days", [_ | _] = days) do
    if Enum.all?(days, &(&1 in @days)) and Enum.uniq(days) == days do
      ordered = Enum.filter(@days, &(&1 in days))
      {:ok, {:days, ordered}}
    else
      {:error, {:invalid, "days"}}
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

  defp condition(name, _arg) when name in ~w(above below is between days lasts all any),
    do: {:error, {:invalid, name}}

  defp condition(name, _arg), do: {:error, {:unknown, name}}

  defp time_bound(text) when is_binary(text) do
    case Time.from_iso8601(text <> ":00") do
      {:ok, time} -> {:ok, time}
      _ -> :error
    end
  end

  defp time_bound(%{"sun" => event} = map) when event in ["sunrise", "sunset"] do
    offset = Map.get(map, "offset", 0)
    allowed? = Enum.all?(Map.keys(map), &(&1 in ["sun", "offset"]))

    if allowed? and is_integer(offset) and offset in -720..720 do
      {:ok, {:sun, String.to_existing_atom(event), offset}}
    else
      :error
    end
  end

  defp time_bound(_other), do: :error

  defp than(number) when is_number(number), do: {:ok, number}

  defp than(%{"of" => of, "plus" => plus} = than) when map_size(than) == 2 and is_number(plus),
    do: with({:ok, of} <- capability(of), do: {:ok, {of, plus}})

  defp than(_than), do: {:error, {:invalid, "than"}}

  defp capability([device, key]) when is_binary(device) and is_binary(key),
    do: {:ok, {device, key}}

  defp capability(_of), do: {:error, {:invalid, "of"}}

  defp only(map, keys) do
    case Map.keys(map) -- keys do
      [] -> :ok
      [key | _] -> {:error, {:unknown, key}}
    end
  end

  defp each(list, fun) do
    result =
      Enum.reduce_while(list, [], fn item, acc ->
        case fun.(item) do
          {:ok, value} -> {:cont, [value | acc]}
          error -> {:halt, error}
        end
      end)

    if is_list(result), do: {:ok, Enum.reverse(result)}, else: result
  end
end
