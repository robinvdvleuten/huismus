defmodule HuismusWeb.RuleDraft do
  @moduledoc """
  A rule as the form has it: everything is text, in the units people use, and
  may be missing. Lines, settings and conditions have ids, so that the inputs
  keep their place when one is added, moved or deleted.

  A line has a list of settings, each for one capability, and so has the
  otherwise. A line also has one list of conditions, of which all or one must hold, and each
  can have to hold for a time. The format can nest further; no form makes
  such a rule, and `from_rule/2` says so.
  """

  alias HuismusWeb.Capability

  def new, do: %{"lines" => [line([setting()])], "otherwise" => []}

  defp line(settings) do
    %{"id" => id(), "settings" => settings, "match" => "all", "conditions" => [condition()]}
  end

  defp setting(of \\ ""), do: %{"id" => id(), "of" => of, "value" => ""}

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

        line
        |> Map.merge(Map.take(changes, ["match"]))
        |> Map.update!("settings", &merge_each(&1, changes["settings"]))
        |> Map.update!("conditions", &merge_each(&1, changes["conditions"]))
      end

    %{"lines" => lines, "otherwise" => merge_each(draft["otherwise"], params["otherwise"])}
  end

  defp merge_each(items, changes),
    do: Enum.map(items, &Map.merge(&1, changes[&1["id"]] || %{}))

  @doc """
  The draft as text for a hidden input. After a reconnect the page starts
  afresh, and `recover/1` makes the draft of what the form sends then.
  """
  def to_text(draft), do: Jason.encode!(draft)

  def recover(%{"draft" => text} = params), do: text |> Jason.decode!() |> merge(params)

  @doc "Adds a line for the same devices as the last one."
  def add_line(draft) do
    settings =
      case List.last(draft["lines"]) do
        nil -> [setting()]
        line -> Enum.map(line["settings"], &setting(&1["of"]))
      end

    Map.update!(draft, "lines", &(&1 ++ [line(settings)]))
  end

  def delete_line(draft, id),
    do: Map.update!(draft, "lines", &without(&1, id))

  @doc "Moves a line up, before the one above it."
  def raise_line(draft, id) do
    Map.update!(draft, "lines", fn lines ->
      index = Enum.find_index(lines, &(&1["id"] == id))
      if index in [nil, 0], do: lines, else: Enum.slide(lines, index, index - 1)
    end)
  end

  @doc "Adds a setting to a line, or to the otherwise when `line_id` is nil."
  def add_setting(draft, nil) do
    # What a line sets most often needs an otherwise.
    of_lines = for line <- draft["lines"], setting <- line["settings"], do: setting["of"]
    left = of_lines -- Enum.map(draft["otherwise"], & &1["of"])
    Map.update!(draft, "otherwise", &(&1 ++ [setting(List.first(left, ""))]))
  end

  def add_setting(draft, line_id),
    do: update_line(draft, line_id, "settings", &(&1 ++ [setting()]))

  def delete_setting(draft, nil, id), do: Map.update!(draft, "otherwise", &without(&1, id))

  def delete_setting(draft, line_id, id),
    do: update_line(draft, line_id, "settings", &without(&1, id))

  def add_condition(draft, line_id),
    do: update_line(draft, line_id, "conditions", &(&1 ++ [condition()]))

  def delete_condition(draft, line_id, id),
    do: update_line(draft, line_id, "conditions", &without(&1, id))

  defp without(items, id), do: Enum.reject(items, &(&1["id"] == id))

  defp update_line(draft, line_id, field, fun) do
    Map.update!(draft, "lines", fn lines ->
      for line <- lines,
          do: if(line["id"] == line_id, do: Map.update!(line, field, fun), else: line)
    end)
  end

  @doc "The capability an input chose, or nil."
  def chosen(text, capabilities), do: capabilities[of(text)]

  @doc """
  What the condition compares with, or "" for a fixed value. A comparison that
  was chosen before stays in the draft, but does not count for a capability in
  another unit.
  """
  def other(condition, capabilities) do
    case {chosen(condition["of"], capabilities), chosen(condition["other"], capabilities)} do
      {%{kind: kind}, %{kind: other}} ->
        if comparable?(kind, other) and condition["other"] != condition["of"],
          do: condition["other"],
          else: ""

      _not_chosen_or_gone ->
        condition["other"]
    end
  end

  @doc "Whether two kinds are measured in the same unit."
  def comparable?(kind, other), do: other.type == :number and other.unit == kind.unit

  @doc "A capability as the value of an option."
  def option({device_id, key}), do: "#{device_id}/#{key}"

  @doc "The capability of an option, as `{device_id, key}`."
  def of(text), do: text |> String.split("/", parts: 2) |> List.to_tuple()

  @doc """
  The draft as the JSON of a rule, or `{:error, :incomplete}`, or an error
  with the number of its line, or `:otherwise`: `{:until, number}` when it would
  end before it starts, `{:twice, number}` when it sets one thing twice.
  """
  def to_json(draft, capabilities) do
    with {:ok, lines} <- lines(draft["lines"], capabilities),
         {:ok, otherwise} <- settings(draft["otherwise"], :otherwise, capabilities) do
      json = %{"version" => 1, "kind" => "while", "lines" => lines}
      {:ok, if(otherwise == %{}, do: json, else: Map.put(json, "otherwise", otherwise))}
    end
  end

  defp lines(lines, capabilities) do
    lines
    |> Enum.with_index(1)
    |> each(fn {line, number} ->
      with {:ok, set} <- settings(line["settings"], number, capabilities),
           {:ok, conditions} <- each(line["conditions"], &condition(&1, number, capabilities)),
           {:ok, condition} <- join(line["match"], conditions),
           do: {:ok, %{"id" => line["id"], "if" => condition, "set" => set}}
    end)
  end

  defp settings(settings, number, capabilities) do
    with {:ok, settings} <- each(settings, &setting(&1, capabilities)) do
      if Enum.uniq_by(settings, &elem(&1, 0)) == settings,
        do: {:ok, Enum.reduce(settings, %{}, &put_setting/2)},
        else: {:error, {:twice, number}}
    end
  end

  defp setting(setting, capabilities) do
    with %{kind: kind} <- chosen(setting["of"], capabilities) || {:error, :incomplete},
         {:ok, value} <- read(kind, setting["value"]),
         do: {:ok, {of(setting["of"]), value}}
  end

  defp put_setting({{device, key}, value}, set),
    do: Map.update(set, device, %{key => value}, &Map.put(&1, key, value))

  defp join(_match, []), do: {:error, :incomplete}
  defp join(_match, [condition]), do: {:ok, condition}
  defp join("any", conditions), do: {:ok, %{"any" => conditions}}
  defp join(_all, conditions), do: {:ok, %{"all" => conditions}}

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
         {:ok, than_json} <- than(other(condition, capabilities), than, capabilities) do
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
    if Enum.all?(rule.lines, &flat?(&1.if)) do
      {:ok,
       %{
         "lines" => Enum.map(rule.lines, &from_line(&1, capabilities)),
         "otherwise" => from_set(rule.otherwise, capabilities)
       }}
    else
      :error
    end
  end

  defp from_set(set, capabilities) do
    for {device, values} <- set, {key, value} <- values, of = {device, key} do
      if capabilities[of],
        do: %{setting(option(of)) | "value" => input(of, value, capabilities)},
        else: setting()
    end
    |> Enum.sort_by(&(capabilities[of(&1["of"])] || %{device: ""}).device)
  end

  defp flat?({name, conditions}) when name in [:all, :any], do: Enum.all?(conditions, &single?/1)
  defp flat?(condition), do: single?(condition)

  defp single?({:lasts, _minutes, {name, _, _}}) when name in [:lasts, :between], do: false
  defp single?({:lasts, _minutes, condition}), do: single?(condition)
  defp single?({name, _conditions}) when name in [:all, :any], do: false
  defp single?(_condition), do: true

  defp from_line(line, capabilities) do
    {match, conditions} =
      case line.if do
        {name, conditions} when name in [:all, :any] -> {to_string(name), conditions}
        condition -> {"all", [condition]}
      end

    %{
      "id" => line.id,
      "settings" => from_set(line.set, capabilities),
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
