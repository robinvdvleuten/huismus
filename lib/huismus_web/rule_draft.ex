defmodule HuismusWeb.RuleDraft do
  @moduledoc """
  A rule as the form has it: everything is text, in the units people use, and
  may be missing. Lines and conditions have ids, so that the inputs keep
  their place when one is added, moved or deleted.

  A line has one list of conditions, of which all or one must hold, and each
  can have to hold for a time. The format can nest further; no form makes
  such a rule, and `from_rule/2` says so.
  """

  alias HuismusWeb.Capability

  def new,
    do: %{"target" => "", "lines" => [line()], "otherwise" => "leave", "otherwise_value" => ""}

  defp line do
    %{"id" => id(), "value" => "", "match" => "all", "conditions" => [condition()]}
  end

  defp condition do
    %{
      "id" => id(),
      "of" => "",
      "compare" => "above",
      "other" => "",
      "than" => "",
      "until" => "",
      "value" => "",
      "from" => "",
      "to" => "",
      "minutes" => ""
    }
  end

  # Never one that was used before, as the engine remembers a line by its id.
  defp id, do: Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

  @doc "Puts what the form sent in the draft. What it did not show stays as it was."
  def merge(draft, params) do
    lines =
      for line <- draft["lines"] do
        changes = params["lines"][line["id"]] || %{}

        conditions =
          for condition <- line["conditions"],
              do: Map.merge(condition, changes["conditions"][condition["id"]] || %{})

        line |> Map.merge(changes) |> Map.put("conditions", conditions)
      end

    draft |> Map.merge(params) |> Map.put("lines", lines)
  end

  def add_line(draft), do: Map.update!(draft, "lines", &(&1 ++ [line()]))

  def delete_line(draft, id),
    do: Map.update!(draft, "lines", fn lines -> Enum.reject(lines, &(&1["id"] == id)) end)

  @doc "Moves a line up, before the one above it."
  def raise_line(draft, id) do
    Map.update!(draft, "lines", fn lines ->
      index = Enum.find_index(lines, &(&1["id"] == id))
      if index in [nil, 0], do: lines, else: Enum.slide(lines, index, index - 1)
    end)
  end

  def add_condition(draft, line_id),
    do: update_conditions(draft, line_id, &(&1 ++ [condition()]))

  def delete_condition(draft, line_id, id),
    do: update_conditions(draft, line_id, fn all -> Enum.reject(all, &(&1["id"] == id)) end)

  defp update_conditions(draft, line_id, fun) do
    Map.update!(draft, "lines", fn lines ->
      for line <- lines,
          do: if(line["id"] == line_id, do: Map.update!(line, "conditions", fun), else: line)
    end)
  end

  @doc "The capability an input chose, or nil."
  def chosen(text, capabilities), do: capabilities[of(text)]

  @doc "A capability as the value of an option."
  def option({device_id, key}), do: "#{device_id}/#{key}"

  defp of(text), do: text |> String.split("/", parts: 2) |> List.to_tuple()

  @doc """
  The draft as the JSON of a rule, or `{:error, :incomplete}`, or
  `{:error, {:until, number}}` for a line that would end before it starts.
  """
  def to_json(draft, capabilities) do
    with %{kind: kind} <- chosen(draft["target"], capabilities) || {:error, :incomplete},
         {device, key} = of(draft["target"]),
         {:ok, lines} <- lines(draft["lines"], key, kind, capabilities),
         {:ok, otherwise} <- otherwise(draft, key, kind) do
      {:ok,
       Map.merge(otherwise, %{
         "version" => 1,
         "kind" => "while",
         "target" => %{"device" => device, "keys" => [key]},
         "lines" => lines
       })}
    end
  end

  defp lines(lines, key, kind, capabilities) do
    lines
    |> Enum.with_index(1)
    |> each(fn {line, number} ->
      with {:ok, value} <- read(kind, line["value"]),
           {:ok, conditions} <- each(line["conditions"], &condition(&1, number, capabilities)),
           {:ok, condition} <- join(line["match"], conditions),
           do: {:ok, %{"id" => line["id"], "if" => condition, "set" => %{key => value}}}
    end)
  end

  defp join(_match, []), do: {:error, :incomplete}
  defp join(_match, [condition]), do: {:ok, condition}
  defp join("any", conditions), do: {:ok, %{"any" => conditions}}
  defp join(_all, conditions), do: {:ok, %{"all" => conditions}}

  defp otherwise(%{"otherwise" => "set"} = draft, key, kind) do
    with {:ok, value} <- read(kind, draft["otherwise_value"]),
         do: {:ok, %{"otherwise" => %{key => value}}}
  end

  defp otherwise(_draft, _key, _kind), do: {:ok, %{}}

  defp condition(condition, number, capabilities) do
    with {:ok, json} <- simple(condition, number, capabilities),
         do: lasts(json, condition["minutes"])
  end

  # The form does not ask it of a time.
  defp lasts(%{"between" => _} = json, _minutes), do: {:ok, json}
  defp lasts(json, ""), do: {:ok, json}

  defp lasts(json, minutes) do
    case Integer.parse(minutes) do
      {minutes, ""} when minutes > 0 -> {:ok, %{"lasts" => %{"minutes" => minutes, "if" => json}}}
      {0, ""} -> {:ok, json}
      _ -> {:error, :incomplete}
    end
  end

  defp simple(%{"of" => "time", "from" => from, "to" => to}, _number, _capabilities) do
    if from != "" and to != "",
      do: {:ok, %{"between" => %{"from" => from, "to" => to}}},
      else: {:error, :incomplete}
  end

  defp simple(condition, number, capabilities) do
    case chosen(condition["of"], capabilities) do
      %{kind: %{type: :number} = kind} -> threshold(condition, kind, number, capabilities)
      %{kind: kind} -> is(condition, kind)
      nil -> {:error, :incomplete}
    end
  end

  defp is(condition, kind) do
    with {:ok, value} <- read(kind, condition["value"]),
         do: {:ok, %{"is" => %{"of" => pair(condition["of"]), "value" => value}}}
  end

  defp threshold(condition, kind, number, capabilities) do
    with {:ok, than} <- read(kind, condition["than"]),
         {:ok, until} <- read(kind, condition["until"]),
         {:ok, than_json} <- than(condition["other"], than, capabilities) do
      name = if condition["compare"] == "below", do: "below", else: "above"
      margin = Float.round(if(name == "above", do: than - until, else: until - than), 6)
      json = %{"of" => pair(condition["of"]), "than" => than_json, "margin" => margin}
      if margin < 0, do: {:error, {:until, number}}, else: {:ok, %{name => json}}
    end
  end

  defp than("", number, _capabilities), do: {:ok, number}

  defp than(other, number, capabilities) do
    if chosen(other, capabilities),
      do: {:ok, %{"of" => pair(other), "plus" => number}},
      else: {:error, :incomplete}
  end

  defp pair(text), do: text |> of() |> Tuple.to_list()

  defp read(kind, text),
    do: with(:error <- Capability.from_input(kind, text), do: {:error, :incomplete})

  defp each(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, done} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, done ++ [value]}}
        error -> {:halt, error}
      end
    end)
  end

  @doc """
  The draft of a `Huismus.Rules.Rule`, or :error when the form cannot show
  it. What belongs to a device that is gone is empty, to choose another.
  """
  def from_rule(rule, capabilities) do
    with [key] <- rule.keys, true <- Enum.all?(rule.lines, &flat?(&1.if)) do
      target = {rule.device, key}

      {:ok,
       %{
         "target" => if(capabilities[target], do: option(target), else: ""),
         "lines" => Enum.map(rule.lines, &from_line(&1, target, capabilities)),
         "otherwise" => if(rule.otherwise, do: "set", else: "leave"),
         "otherwise_value" => input(target, rule.otherwise[key], capabilities)
       }}
    else
      _ -> :error
    end
  end

  defp flat?({name, conditions}) when name in [:all, :any], do: Enum.all?(conditions, &single?/1)
  defp flat?(condition), do: single?(condition)

  defp single?({:lasts, _minutes, {name, _, _}}) when name in [:lasts, :between], do: false
  defp single?({:lasts, _minutes, condition}), do: single?(condition)
  defp single?({name, _conditions}) when name in [:all, :any], do: false
  defp single?(_condition), do: true

  defp from_line(line, {_device, key} = target, capabilities) do
    {match, conditions} =
      case line.if do
        {name, conditions} when name in [:all, :any] -> {to_string(name), conditions}
        condition -> {"all", [condition]}
      end

    %{
      "id" => line.id,
      "value" => input(target, line.set[key], capabilities),
      "match" => match,
      "conditions" => Enum.map(conditions, &Map.merge(condition(), from(&1, capabilities)))
    }
  end

  defp from({:lasts, minutes, condition}, capabilities),
    do: Map.put(from(condition, capabilities), "minutes", to_string(minutes))

  defp from({:between, from, to}, _capabilities),
    do: %{"of" => "time", "from" => clock(from), "to" => clock(to)}

  defp from({:is, of, value}, capabilities) do
    if capabilities[of],
      do: %{"of" => option(of), "value" => to_string(value)},
      else: %{}
  end

  defp from({name, of, than, margin}, capabilities) do
    {other, number} = with number when is_number(number) <- than, do: {nil, number}
    until = if name == :above, do: number - margin, else: number + margin

    if capabilities[of] && (other == nil or capabilities[other]) do
      %{
        "of" => option(of),
        "compare" => to_string(name),
        "other" => if(other, do: option(other), else: ""),
        "than" => input(of, number, capabilities),
        "until" => input(of, until, capabilities)
      }
    else
      %{}
    end
  end

  defp clock(time), do: Calendar.strftime(time, "%H:%M")

  defp input(of, value, capabilities) do
    if capability = capabilities[of],
      do: Capability.to_input(capability.kind, value) || "",
      else: ""
  end
end
