defmodule HuismusWeb.RuleDraft do
  @moduledoc """
  Embedded Ecto schema for a rule in the editor form: values are kept as text
  in display units, with stable IDs on lines, settings, and conditions so
  LiveView `inputs_for` and automatic form recovery preserve every element.

  `to_json/2` converts a draft to rule JSON or returns `{:error, [{path, reason}]}`
  using the same path format as `Huismus.Rules.Check`.
  """
  use Ecto.Schema

  import Ecto.Changeset

  alias Huismus.Rules.Rule
  alias HuismusWeb.{Capability, Clock}
  alias HuismusWeb.RuleDraft.{Condition, Line, Setting}

  @primary_key false
  embedded_schema do
    field :kind, :string, default: "while"
    embeds_many :lines, Line, on_replace: :delete
    embeds_many :otherwise, Setting, on_replace: :delete
    field :on_of, :string, default: ""
    field :on_event, :string, default: ""
    field :guard_match, :string, default: "all"
    embeds_many :guards, Condition, on_replace: :delete
    embeds_many :actions, Setting, on_replace: :delete
  end

  def new do
    %__MODULE__{
      kind: "while",
      lines: [Line.new(id(), [Setting.new(id())], [Condition.new(id())])],
      otherwise: [],
      on_of: "",
      on_event: "",
      guard_match: "all",
      guards: [],
      actions: [Setting.new(id())]
    }
  end

  def changeset(%__MODULE__{} = draft, params \\ %{}) do
    draft
    |> cast(params, [:kind, :on_of, :on_event, :guard_match], empty_values: [])
    |> cast_embed(:lines, with: &Line.changeset/2)
    |> cast_embed(:otherwise, with: &Setting.changeset/2)
    |> cast_embed(:guards, with: &Condition.changeset/2)
    |> cast_embed(:actions, with: &Setting.changeset/2)
  end

  @doc "Applies form params to `draft` through its Ecto changeset."
  def apply_params(%__MODULE__{} = draft, params) do
    draft |> changeset(params) |> apply_changes()
  end

  # Never one that was used before, as the engine remembers a line by its id.
  defp id, do: Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)

  @doc "Adds a line for the same devices as the last one."
  def add_line(%__MODULE__{} = draft) do
    settings =
      case List.last(draft.lines) do
        nil -> [Setting.new(id())]
        line -> Enum.map(line.settings, &Setting.new(id(), &1.of))
      end

    %{draft | lines: draft.lines ++ [Line.new(id(), settings, [Condition.new(id())])]}
  end

  def delete_line(%__MODULE__{} = draft, line_id),
    do: %{draft | lines: without(draft.lines, line_id)}

  @doc "Moves a line up, before the one above it."
  def raise_line(%__MODULE__{} = draft, line_id) do
    lines =
      case Enum.find_index(draft.lines, &(&1.id == line_id)) do
        index when index in [nil, 0] -> draft.lines
        index -> Enum.slide(draft.lines, index, index - 1)
      end

    %{draft | lines: lines}
  end

  @doc "Adds a setting to a line, or to the otherwise when `line_id` is nil."
  def add_setting(%__MODULE__{} = draft, nil) do
    # What a line sets most often needs an otherwise.
    of_lines = for line <- draft.lines, setting <- line.settings, do: setting.of
    left = of_lines -- Enum.map(draft.otherwise, & &1.of)
    %{draft | otherwise: draft.otherwise ++ [Setting.new(id(), List.first(left, ""))]}
  end

  def add_setting(%__MODULE__{} = draft, line_id),
    do: update_line(draft, line_id, &%{&1 | settings: &1.settings ++ [Setting.new(id())]})

  def delete_setting(%__MODULE__{} = draft, nil, setting_id),
    do: %{draft | otherwise: without(draft.otherwise, setting_id)}

  def delete_setting(%__MODULE__{} = draft, line_id, setting_id),
    do: update_line(draft, line_id, &%{&1 | settings: without(&1.settings, setting_id)})

  def add_condition(%__MODULE__{} = draft, line_id),
    do: update_line(draft, line_id, &%{&1 | conditions: &1.conditions ++ [Condition.new(id())]})

  def delete_condition(%__MODULE__{} = draft, line_id, condition_id),
    do: update_line(draft, line_id, &%{&1 | conditions: without(&1.conditions, condition_id)})

  @doc "Switches the draft between `\"while\"` and `\"when\"` rule types."
  def set_kind(%__MODULE__{} = draft, kind) when kind in ["while", "when"],
    do: %{draft | kind: kind}

  def add_guard(%__MODULE__{} = draft),
    do: %{draft | guards: draft.guards ++ [Condition.new(id())]}

  def delete_guard(%__MODULE__{} = draft, guard_id),
    do: %{draft | guards: without(draft.guards, guard_id)}

  def add_action(%__MODULE__{} = draft),
    do: %{draft | actions: draft.actions ++ [Setting.new(id())]}

  def delete_action(%__MODULE__{} = draft, action_id),
    do: %{draft | actions: without(draft.actions, action_id)}

  defp without(items, target_id), do: Enum.reject(items, &(&1.id == target_id))

  defp update_line(%__MODULE__{} = draft, line_id, fun) do
    lines = Enum.map(draft.lines, &if(&1.id == line_id, do: fun.(&1), else: &1))
    %{draft | lines: lines}
  end

  @doc "The capability an input chose, or nil."
  def chosen(text, capabilities), do: capabilities[of(text)]

  @doc """
  What the condition compares with, or "" for a fixed value. A comparison that
  was chosen before stays in the draft, but does not count for a capability in
  another unit.
  """
  def other(%Condition{} = condition, capabilities) do
    case {chosen(condition.of, capabilities), chosen(condition.other, capabilities)} do
      {%{kind: kind}, %{kind: other}} ->
        if comparable?(kind, other) and condition.other != condition.of,
          do: condition.other,
          else: ""

      _not_chosen_or_gone ->
        condition.other
    end
  end

  @doc "Whether two kinds are measured in the same unit."
  def comparable?(kind, other), do: other.type == :number and other.unit == kind.unit

  @doc "A capability as the value of an option."
  def option({device_id, key}), do: "#{device_id}/#{key}"

  @doc "The capability of an option, as `{device_id, key}`."
  def of(text) when is_binary(text), do: text |> String.split("/", parts: 2) |> List.to_tuple()
  def of(_), do: {""}

  @doc """
  Converts `draft` to rule JSON, or returns `{:error, [{path, reason}]}` using
  the same path format as `Huismus.Rules.Check`.
  """
  def to_json(%__MODULE__{kind: "when"} = draft, capabilities) do
    with {:ok, on} <- trigger_to_json(draft, capabilities),
         {:ok, guard} <- guards_to_json(draft.guards, draft.guard_match, capabilities),
         {:ok, actions} <-
           settings_to_json(draft.actions, [:do], capabilities, allow_toggle: true) do
      json = %{"version" => 1, "kind" => "when", "on" => on, "do" => actions}
      {:ok, if(guard, do: Map.put(json, "if", guard), else: json)}
    end
  end

  def to_json(%__MODULE__{} = draft, capabilities) do
    with {:ok, lines} <- lines_to_json(draft.lines, capabilities),
         {:ok, otherwise} <- settings_to_json(draft.otherwise, [:otherwise], capabilities) do
      json = %{"version" => 1, "kind" => "while", "lines" => lines}
      {:ok, if(otherwise == %{}, do: json, else: Map.put(json, "otherwise", otherwise))}
    end
  end

  defp trigger_to_json(draft, capabilities) do
    case chosen(draft.on_of, capabilities) do
      %{kind: %{type: :event} = kind} ->
        if draft.on_event in (kind.values || []) do
          {:ok, %{"of" => pair(draft.on_of), "event" => draft.on_event}}
        else
          {:error, [{[:on], :incomplete}]}
        end

      %{kind: _other} ->
        {:error, [{[:on], :not_an_event}]}

      nil ->
        {:error, [{[:on], :incomplete}]}
    end
  end

  defp guards_to_json([], _match, _capabilities), do: {:ok, nil}

  defp guards_to_json(guards, match, capabilities) do
    with {:ok, parsed} <-
           each(guards, fn guard ->
             if guard.minutes not in [nil, "", "0"] do
               {:error, [{[:if], :not_in_when}]}
             else
               simple_to_json(guard, [:if], capabilities)
             end
           end) do
      join(match, parsed, [:if])
    end
  end

  defp lines_to_json([], _capabilities), do: {:error, [{[:rule], {:invalid, "lines"}}]}

  defp lines_to_json(lines, capabilities) do
    each(lines, fn line ->
      with {:ok, set} <- settings_to_json(line.settings, [:line, line.id, :set], capabilities),
           {:ok, conditions} <-
             each(line.conditions, &condition_to_json(&1, [:line, line.id, :if], capabilities)),
           {:ok, condition} <- join(line.match, conditions, [:line, line.id, :if]),
           do: {:ok, %{"id" => line.id, "if" => condition, "set" => set}}
    end)
  end

  defp settings_to_json(settings, path, capabilities, opts \\ []) do
    allow_toggle? = Keyword.get(opts, :allow_toggle, false)

    with {:ok, pairs} <- each(settings, &setting_to_json(&1, path, capabilities, allow_toggle?)) do
      if Enum.uniq_by(pairs, &elem(&1, 0)) == pairs,
        do: {:ok, Enum.reduce(pairs, %{}, &put_setting/2)},
        else: {:error, [{path, :twice}]}
    end
  end

  defp setting_to_json(%Setting{} = setting, path, capabilities, allow_toggle?) do
    with %{kind: kind} <- chosen(setting.of, capabilities) || {:error, [{path, :incomplete}]},
         {:ok, value} <- read_setting(kind, setting.value, path, allow_toggle?),
         do: {:ok, {of(setting.of), value}}
  end

  defp read_setting(%{type: :boolean}, "toggle", _path, true), do: {:ok, %{"toggle" => true}}
  defp read_setting(kind, text, path, _allow_toggle?), do: read(kind, text, path)

  defp put_setting({{device, key}, value}, set),
    do: Map.update(set, device, %{key => value}, &Map.put(&1, key, value))

  defp join(_match, [], path), do: {:error, [{path, :incomplete}]}
  defp join(_match, [condition], _path), do: {:ok, condition}
  defp join("any", conditions, _path), do: {:ok, %{"any" => conditions}}
  defp join(_all, conditions, _path), do: {:ok, %{"all" => conditions}}

  defp condition_to_json(%Condition{} = condition, path, capabilities) do
    with {:ok, json} <- simple_to_json(condition, path, capabilities),
         do: lasts(json, condition.minutes, path)
  end

  # The form does not ask it of a time or days.
  defp lasts(%{"between" => _} = json, _minutes, _path), do: {:ok, json}
  defp lasts(%{"days" => _} = json, _minutes, _path), do: {:ok, json}
  defp lasts(json, "", _path), do: {:ok, json}

  defp lasts(json, minutes, path) do
    case Integer.parse(minutes) do
      {minutes, ""} when minutes > 0 -> {:ok, %{"lasts" => %{"minutes" => minutes, "if" => json}}}
      {0, ""} -> {:ok, json}
      _ -> {:error, [{path, :incomplete}]}
    end
  end

  defp simple_to_json(%Condition{of: "time"} = condition, path, _capabilities) do
    with {:ok, from} <- bound_to_json(condition.from_kind, condition.from, condition.from_offset),
         {:ok, to} <- bound_to_json(condition.to_kind, condition.to, condition.to_offset) do
      {:ok, %{"between" => %{"from" => from, "to" => to}}}
    else
      _ -> {:error, [{path, :incomplete}]}
    end
  end

  defp simple_to_json(%Condition{of: "days", days: days}, path, _capabilities) do
    selected = Enum.filter(Rule.day_keys(), &(&1 in (days || [])))
    if selected != [], do: {:ok, %{"days" => selected}}, else: {:error, [{path, :incomplete}]}
  end

  defp simple_to_json(%Condition{} = condition, path, capabilities) do
    case chosen(condition.of, capabilities) do
      %{kind: %{type: :number} = kind} -> threshold(condition, kind, path, capabilities)
      %{kind: kind} -> is_condition(condition, kind, path)
      nil -> {:error, [{path, :incomplete}]}
    end
  end

  defp bound_to_json("clock", time, _offset) when is_binary(time) and time != "",
    do: {:ok, time}

  defp bound_to_json(sun, _time, offset_text) when sun in ["sunrise", "sunset"] do
    offset_text = if offset_text in [nil, ""], do: "0", else: offset_text

    case Integer.parse(offset_text) do
      {offset, ""} when offset in -720..720 -> {:ok, %{"sun" => sun, "offset" => offset}}
      _ -> :error
    end
  end

  defp bound_to_json(_kind, _time, _offset), do: :error

  defp is_condition(condition, kind, path) do
    with {:ok, value} <- read(kind, condition.value, path),
         do: {:ok, %{"is" => %{"of" => pair(condition.of), "value" => value}}}
  end

  defp threshold(condition, kind, path, capabilities) do
    with {:ok, than} <- read(kind, condition.than, path),
         {:ok, until} <- read(kind, condition.until, path),
         {:ok, than_json} <- than(other(condition, capabilities), than, path, capabilities) do
      name = if condition.compare == "below", do: "below", else: "above"
      margin = Float.round(if(name == "above", do: than - until, else: until - than), 6)
      json = %{"of" => pair(condition.of), "than" => than_json, "margin" => margin}
      if margin < 0, do: {:error, [{path, :until}]}, else: {:ok, %{name => json}}
    end
  end

  defp than("", number, _path, _capabilities), do: {:ok, number}

  defp than(other, number, path, capabilities) do
    if chosen(other, capabilities),
      do: {:ok, %{"of" => pair(other), "plus" => number}},
      else: {:error, [{path, :incomplete}]}
  end

  defp pair(text), do: text |> of() |> Tuple.to_list()

  defp read(kind, text, path),
    do: with(:error <- Capability.from_input(kind, text), do: {:error, [{path, :incomplete}]})

  defp each(items, fun) do
    Enum.reduce_while(items, {:ok, []}, fn item, {:ok, done} ->
      case fun.(item) do
        {:ok, value} -> {:cont, {:ok, [value | done]}}
        error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, done} -> {:ok, Enum.reverse(done)}
      error -> error
    end
  end

  @doc """
  The draft of a `Huismus.Rules.Rule`, or `:error` when the form cannot show
  it. What belongs to a device that is gone is empty, to choose another.
  """
  def from_rule(%Rule{kind: :when} = rule, capabilities) do
    if rule.if == nil or flat?(rule.if) do
      {on_of, on_event} =
        case rule.on do
          {of, event} ->
            if capabilities[of], do: {option(of), event}, else: {"", ""}

          _ ->
            {"", ""}
        end

      {guard_match, guards} =
        case rule.if do
          nil -> {"all", []}
          {name, conds} when name in [:all, :any] -> {to_string(name), conds}
          single -> {"all", [single]}
        end

      {:ok,
       %__MODULE__{
         kind: "when",
         on_of: on_of,
         on_event: on_event,
         guard_match: guard_match,
         guards: Enum.map(guards, &Condition.new(id(), from(&1, capabilities))),
         actions: from_set(rule.do, capabilities),
         lines: [Line.new(id(), [Setting.new(id())], [Condition.new(id())])],
         otherwise: []
       }}
    else
      :error
    end
  end

  def from_rule(rule, capabilities) do
    if Enum.all?(rule.lines, &flat?(&1.if)) do
      {:ok,
       %__MODULE__{
         kind: "while",
         lines: Enum.map(rule.lines, &from_line(&1, capabilities)),
         otherwise: from_set(rule.otherwise, capabilities),
         actions: [Setting.new(id())],
         guards: []
       }}
    else
      :error
    end
  end

  defp from_set(set, capabilities) do
    for {device, values} <- set, {key, value} <- values, of = {device, key} do
      if capabilities[of] do
        text = if value == :toggle, do: "toggle", else: input(of, value, capabilities)
        Setting.new(id(), option(of), text)
      else
        Setting.new(id())
      end
    end
    |> Enum.sort_by(&(capabilities[of(&1.of)] || %{device: ""}).device)
  end

  defp flat?({name, conditions}) when name in [:all, :any], do: Enum.all?(conditions, &single?/1)
  defp flat?(condition), do: single?(condition)

  defp single?({:lasts, _minutes, {name, _, _}}) when name in [:lasts, :between], do: false
  defp single?({:lasts, _minutes, {:days, _}}), do: false
  defp single?({:lasts, _minutes, condition}), do: single?(condition)
  defp single?({name, _conditions}) when name in [:all, :any], do: false
  defp single?(_condition), do: true

  defp from_line(line, capabilities) do
    {match, conditions} =
      case line.if do
        {name, conditions} when name in [:all, :any] -> {to_string(name), conditions}
        condition -> {"all", [condition]}
      end

    Line.new(
      line.id,
      from_set(line.set, capabilities),
      Enum.map(conditions, &Condition.new(id(), from(&1, capabilities))),
      match
    )
  end

  defp from({:lasts, minutes, condition}, capabilities),
    do: Map.put(from(condition, capabilities), :minutes, to_string(minutes))

  defp from({:between, from, to}, _capabilities) do
    Map.merge(
      %{of: "time"},
      Map.merge(from_bound(from, :from), from_bound(to, :to))
    )
  end

  defp from({:days, days}, _capabilities), do: %{of: "days", days: days}

  defp from({:is, of, value}, capabilities) do
    if capabilities[of],
      do: %{of: option(of), value: to_string(value)},
      else: %{}
  end

  defp from({name, of, than, margin}, capabilities) do
    {other, number} = with number when is_number(number) <- than, do: {nil, number}
    until = if name == :above, do: number - margin, else: number + margin

    if capabilities[of] && (other == nil or capabilities[other]) do
      %{
        of: option(of),
        compare: to_string(name),
        other: if(other, do: option(other), else: ""),
        than: input(of, number, capabilities),
        until: input(of, until, capabilities)
      }
    else
      %{}
    end
  end

  defp from_bound(%Time{} = time, :from), do: %{from_kind: "clock", from: Clock.format_time(time)}
  defp from_bound(%Time{} = time, :to), do: %{to_kind: "clock", to: Clock.format_time(time)}

  defp from_bound({:sun, event, offset}, :from),
    do: %{from_kind: Atom.to_string(event), from_offset: to_string(offset)}

  defp from_bound({:sun, event, offset}, :to),
    do: %{to_kind: Atom.to_string(event), to_offset: to_string(offset)}

  defp input(of, value, capabilities) do
    if capability = capabilities[of],
      do: Capability.to_input(capability.kind, value) || "",
      else: ""
  end
end
