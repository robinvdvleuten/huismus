defmodule HuismusWeb.RuleComponents do
  @moduledoc """
  Shows a rule in words, with why each line holds or not, and has the words
  for what a rule sets and which line decides.
  """
  use HuismusWeb, :html

  alias Huismus.Rules.{Engine, Rule}
  alias HuismusWeb.{Capability, Clock}

  @doc """
  The rules of `Huismus.Rules.list/0` that can be read, by id: the `rule`, its
  `number` on the page and whether it is `on`.
  """
  def index(saved) do
    for {saved, number} <- Enum.with_index(saved, 1),
        {:ok, rule} <- [Rule.parse(saved.rule)],
        into: %{},
        do: {saved.id, %{rule: rule, number: number, on: saved.enabled}}
  end

  attr :id, :string, required: true
  attr :rule_id, :any, required: true
  attr :rules, :map, required: true, doc: "from `index/1`"
  attr :memory, :map, required: true, doc: "what the engine decided in `world`"
  attr :world, :map, required: true
  attr :capabilities, :map, required: true, doc: "from `HuismusWeb.Capability.index/1`"

  def rule_lines(assigns) do
    assigns =
      assigns
      |> assign(assigns.rules[assigns.rule_id])
      |> assign(:known, Engine.known(assigns.world, assigns.memory))

    assigns = assign(assigns, :named, match?([_, _ | _], Rule.devices(assigns.rule)))

    ~H"""
    <%= if @rule.kind == :when do %>
      <div id={@id} class="space-y-2 border-l-4 border-base-300 pl-3 text-sm">
        <p class="font-medium">
          {trigger_text(@rule.on, @capabilities)}
        </p>
        <ul :if={@rule.if != nil} class="space-y-1">
          <li
            :for={why <- Engine.explain_condition(@rule.if, @memory, @world)}
            class="flex gap-2"
          >
            <.holds :if={@on} holds={why.holds} />
            <span>
              {condition_text(why.if, @capabilities)}
              <span class="whitespace-nowrap text-base-content/70">
                ({now_text(why.if, @known, @capabilities)})
              </span>
            </span>
          </li>
        </ul>
        <ul class="mt-1 space-y-1">
          <li :for={{device, values} <- by_name(@rule.do, @capabilities)}>
            <strong>
              {if @named,
                do: set_text(device, values, @capabilities),
                else: values_text(device, values, @capabilities)}
            </strong>
          </li>
        </ul>
      </div>
    <% else %>
      <ol id={@id} class="space-y-3 text-sm">
        <li
          :for={{line, number} <- Enum.with_index(@rule.lines, 1)}
          id={"#{@id}-#{line.id}"}
          class={["border-l-4 pl-3", line_class(@memory, {@rule_id, line.id})]}
        >
          <p :if={text = line_heading(line.if, number, @rule.lines)} class="text-base-content/70">
            {text}
          </p>
          <ul class="space-y-1">
            <li :for={why <- Engine.explain(@rule_id, line, @memory, @world)} class="flex gap-2">
              <.holds :if={@on} holds={why.holds} />
              <span>
                {condition_text(why.if, @capabilities)}
                <span class="whitespace-nowrap text-base-content/70">
                  ({now_text(why.if, @known, @capabilities)}{since_text(why)})
                </span>
              </span>
            </li>
          </ul>
          <.warning :for={alarm <- lost_alarms(line, @memory, @world)}>
            {gettext(
              "%{alarm} is not known now. It stays on until the device reports that it is off.",
              alarm: capability_text(alarm, @capabilities)
            )}
          </.warning>
          <.warning :if={note = unknown_note(@memory.lines[{@rule_id, line.id}])}>{note}</.warning>
          <.settings set={line.set} by={{@rule_id, line.id}} {settings_assigns(assigns)} />
        </li>
        <li
          :if={@rule.otherwise != %{}}
          id={"#{@id}-otherwise"}
          class={["border-l-4 pl-3", line_class(@memory, {@rule_id, :otherwise})]}
        >
          <p class="text-base-content/70">{gettext("Otherwise")}</p>
          <.settings set={@rule.otherwise} by={{@rule_id, :otherwise}} {settings_assigns(assigns)} />
        </li>
      </ol>
    <% end %>
    """
  end

  @doc "Formats a `when` rule trigger as human-readable text."
  def trigger_text({of, event}, capabilities) do
    gettext("When %{what} is %{event}",
      what: capability_text(of, capabilities),
      event: value_text(of, event, capabilities)
    )
  end

  defp settings_assigns(assigns), do: Map.take(assigns, [:named, :rules, :memory, :capabilities])

  # The number is how other texts call the line.
  defp line_heading(condition, number, lines) do
    line = if match?([_, _ | _], lines), do: gettext("Line %{number}", number: number)

    case {line, condition} do
      {nil, {:all, [_, _ | _]}} -> gettext("While all of these hold")
      {nil, {:any, [_, _ | _]}} -> gettext("While one of these holds")
      {line, {:all, [_, _ | _]}} -> gettext("%{line}, while all of these hold", line: line)
      {line, {:any, [_, _ | _]}} -> gettext("%{line}, while one of these holds", line: line)
      {line, _condition} -> line
    end
  end

  slot :inner_block, required: true

  def warning(assigns) do
    ~H"""
    <p class="mt-1 flex gap-2 text-sm">
      <.icon name="hero-exclamation-triangle-mini" class="mt-0.5 size-4 flex-none text-warning" />
      <span>{render_slot(@inner_block)}</span>
    </p>
    """
  end

  attr :set, :map, required: true
  attr :by, :any, required: true
  attr :named, :boolean, required: true, doc: "whether to say which device it is"
  attr :rules, :map, required: true
  attr :memory, :map, required: true
  attr :capabilities, :map, required: true

  defp settings(assigns) do
    ~H"""
    <ul class="mt-1 space-y-1">
      <li :for={{device, values} <- by_name(@set, @capabilities)}>
        <strong>
          {if @named,
            do: set_text(device, values, @capabilities),
            else: values_text(device, values, @capabilities)}
        </strong>
        <.turn device={device} by={@by} rules={@rules} memory={@memory} />
      </li>
    </ul>
    """
  end

  attr :device, :string, required: true
  attr :by, :any, required: true, doc: "the line, as `{rule_id, line_id}`"
  attr :rules, :map, required: true
  attr :memory, :map, required: true

  @doc "Whether the line decides on the device now, or which line comes first."
  def turn(assigns) do
    ~H"""
    <%= cond do %>
      <% before = same_before(@device, @by, @rules) -> %>
        <.warning>
          {gettext("Never has its turn: %{line} comes first at the same times.",
            line: by_text(before, elem(@by, 0), @rules)
          )}
        </.warning>
      <% wins?(@memory, @device, @by) -> %>
        <span class="badge badge-neutral badge-sm ml-1">{gettext("Decides")}</span>
      <% @memory.lines[@by][:holds] == true -> %>
        <span class="ml-1 text-base-content/70">
          {gettext("but %{line} comes first",
            line: by_text(@memory.devices[@device].by, elem(@by, 0), @rules)
          )}
        </span>
      <% true -> %>
    <% end %>
    """
  end

  defp by_name(set, capabilities),
    do: Enum.sort_by(set, fn {device, _values} -> device_text(device, capabilities) end)

  attr :of, :any, required: true, doc: "what the condition reads, or \"time\""
  attr :why, :map, default: nil, doc: "its outcome from `Engine.explain/4`, when that is known"
  attr :world, :map, required: true
  attr :capabilities, :map, required: true

  @doc "What a condition reads now, and whether it holds."
  def now(assigns) do
    condition =
      case assigns do
        %{why: %{if: condition}} -> condition
        %{of: "time"} -> {:between, nil, nil}
        %{of: "days"} -> {:days, []}
        %{of: of} -> {:is, of, nil}
      end

    assigns = assign(assigns, :condition, condition)

    ~H"""
    <p class="flex gap-2 text-base-content/70">
      <.holds :if={@why} holds={@why.holds} />
      {now_text(@condition, @world, @capabilities)}{since_text(@why)}
    </p>
    """
  end

  defp since_text(%{since: since}) when since != nil,
    do: ", " <> gettext("since %{time}", time: Clock.local(since))

  defp since_text(_why), do: nil

  attr :holds, :any, required: true

  defp holds(assigns) do
    ~H"""
    <span class="mt-0.5 flex-none">
      <.icon name={holds_icon(@holds)} class={["size-4", @holds == true && "text-success"]} />
      <span class="sr-only">{holds_text(@holds)}</span>
    </span>
    """
  end

  defp holds_icon(true), do: "hero-check-circle-mini"
  defp holds_icon(false), do: "hero-x-mark-mini"
  defp holds_icon(:unknown), do: "hero-question-mark-circle-mini"

  defp holds_text(true), do: gettext("Holds:")
  defp holds_text(false), do: gettext("Does not hold:")
  defp holds_text(:unknown), do: gettext("Unknown:")

  defp wins?(memory, device, by), do: match?(%{by: ^by}, memory.devices[device])

  defp line_class(memory, by) do
    if Enum.any?(memory.devices, fn {_id, wanted} -> wanted.by == by end),
      do: "border-primary",
      else: "border-base-300"
  end

  defp unknown_note(%{unknown_since: since, holds: true}) when since != nil do
    gettext("A value is unknown, so this line keeps holding for ten minutes from %{time}.",
      time: Clock.local(since)
    )
  end

  defp unknown_note(_remembered), do: nil

  defp lost_alarms(line, memory, world) do
    for of <- Enum.uniq(Rule.reads(line.if)),
        of in memory.alarms and not is_map_key(world.values, of),
        do: of
  end

  defp same_before(device, by, rules) do
    by_number = Enum.sort_by(rules, fn {_id, item} -> item.number end)
    turns = Engine.turns(for({id, %{on: true, rule: rule}} <- by_number, do: {id, rule}), device)

    with {_by, condition, _set} <- List.keyfind(turns, by, 0),
         {first, _condition, _set} when first != by <- List.keyfind(turns, condition, 1),
         do: first,
         else: (_ -> nil)
  end

  @doc "Which line decided, for the page of the rule `rule_id`: \"line 2\" or \"rule 1, line 2\"."
  def by_text(nil, _rule_id, _rules), do: gettext("no line holds")

  def by_text({id, line}, rule_id, rules) do
    line = line_text(line, rules[id])

    cond do
      id == rule_id -> line
      rules[id] -> gettext("rule %{number}, %{line}", number: rules[id].number, line: line)
      true -> gettext("a rule that is gone")
    end
  end

  defp line_text(:otherwise, _item), do: gettext("otherwise")
  defp line_text("when", _item), do: gettext("when triggered")

  defp line_text(id, item) do
    case item && Enum.find_index(item.rule.lines, &(&1.id == id)) do
      nil -> gettext("a line that is gone")
      index -> gettext("line %{number}", number: index + 1)
    end
  end

  @doc "The devices of a rule, such as \"Fan and 1 more\"."
  def devices_text(rule, capabilities) do
    case rule |> Rule.devices() |> Enum.map(&device_text(&1, capabilities)) |> Enum.sort() do
      [device] ->
        device

      [device | more] ->
        gettext("%{device} and %{count} more", device: device, count: length(more))
    end
  end

  @doc "The name of a device."
  def device_text(device, capabilities) do
    Enum.find_value(capabilities, gettext("a device that is gone"), fn {{id, _key}, capability} ->
      if id == device, do: capability.device
    end)
  end

  @doc "What is set for a device, such as \"Fan: Fan speed 80 %\"."
  def set_text(device, values, capabilities),
    do: "#{device_text(device, capabilities)}: #{values_text(device, values, capabilities)}"

  @doc "What is set without its device, such as \"Fan speed 80 %\"."
  def values_text(device, values, capabilities) do
    Enum.map_join(values, ", ", fn {key, value} ->
      case {capabilities[{device, key}], value} do
        {nil, :toggle} -> gettext("toggle")
        {nil, value} -> inspect(value)
        {capability, :toggle} -> "#{Capability.name(capability.kind)}: #{gettext("toggle")}"
        {capability, value} -> Capability.text(capability.kind, value, &Capability.exact/2)
      end
    end)
  end

  defp capability_text(of, capabilities) do
    case capabilities[of] do
      nil -> gettext("a device that is gone")
      capability -> Capability.full_name(capability)
    end
  end

  # As someone chose it: 80 %, not 80.0 %.
  defp value_text(of, value, capabilities) do
    case capabilities[of] do
      nil -> inspect(value)
      capability -> Capability.exact(capability.kind, value)
    end
  end

  defp condition_text({:above, of, than, margin}, capabilities) do
    texts = threshold_texts(of, than, -margin, capabilities)

    if margin == 0,
      do: gettext("%{what} is above %{than}", texts),
      else: gettext("%{what} is above %{than}, until below %{until}", texts)
  end

  defp condition_text({:below, of, than, margin}, capabilities) do
    texts = threshold_texts(of, than, margin, capabilities)

    if margin == 0,
      do: gettext("%{what} is below %{than}", texts),
      else: gettext("%{what} is below %{than}, until above %{until}", texts)
  end

  defp condition_text({:is, of, value}, capabilities) do
    case capabilities[of] do
      %{kind: %{type: :boolean} = kind} = capability ->
        "#{capability.device}: #{Capability.text(kind, value)}"

      _ ->
        gettext("%{what} is %{value}",
          what: capability_text(of, capabilities),
          value: value_text(of, value, capabilities)
        )
    end
  end

  defp condition_text({:between, from, to}, _capabilities),
    do:
      gettext("It is between %{from} and %{to}",
        from: bound_text(from),
        to: bound_text(to)
      )

  defp condition_text({:days, days}, _capabilities),
    do: gettext("It is %{days}", days: days_text(days))

  defp condition_text({:lasts, minutes, condition}, capabilities) do
    ngettext(
      "%{condition}, for at least a minute",
      "%{condition}, for at least %{count} minutes",
      minutes,
      condition: condition_text(condition, capabilities)
    )
  end

  # The form does not make lists within lists, but the format allows them.
  defp condition_text({:all, conditions}, capabilities),
    do:
      "(" <> Enum.map_join(conditions, gettext(" and "), &condition_text(&1, capabilities)) <> ")"

  defp condition_text({:any, conditions}, capabilities),
    do:
      "(" <> Enum.map_join(conditions, gettext(" or "), &condition_text(&1, capabilities)) <> ")"

  defp bound_text(%Time{} = time), do: Clock.format_time(time)
  defp bound_text({:sun, :sunrise, 0}), do: gettext("sunrise")
  defp bound_text({:sun, :sunset, 0}), do: gettext("sunset")

  defp bound_text({:sun, :sunrise, offset}) when offset > 0,
    do: gettext("sunrise + %{minutes} min", minutes: offset)

  defp bound_text({:sun, :sunrise, offset}),
    do: gettext("sunrise − %{minutes} min", minutes: -offset)

  defp bound_text({:sun, :sunset, offset}) when offset > 0,
    do: gettext("sunset + %{minutes} min", minutes: offset)

  defp bound_text({:sun, :sunset, offset}),
    do: gettext("sunset − %{minutes} min", minutes: -offset)

  defp days_text(days) do
    case days do
      ~w(mon tue wed thu fri) -> gettext("Mon–Fri")
      ~w(sat sun) -> gettext("Sat–Sun")
      ~w(mon tue wed thu fri sat sun) -> gettext("every day")
      list -> Enum.map_join(list, ", ", &day_label/1)
    end
  end

  defp day_label("mon"), do: gettext("Mon")
  defp day_label("tue"), do: gettext("Tue")
  defp day_label("wed"), do: gettext("Wed")
  defp day_label("thu"), do: gettext("Thu")
  defp day_label("fri"), do: gettext("Fri")
  defp day_label("sat"), do: gettext("Sat")
  defp day_label("sun"), do: gettext("Sun")

  defp threshold_texts(of, than, to_until, capabilities) do
    [
      what: capability_text(of, capabilities),
      than: than_text(of, than, capabilities),
      until: than_text(of, add(than, to_until), capabilities)
    ]
  end

  defp add({other, plus}, number), do: {other, plus + number}
  defp add(than, number), do: than + number

  defp than_text(of, {other, plus}, capabilities) do
    name = capability_text(other, capabilities)

    cond do
      plus == 0 -> name
      plus > 0 -> "#{name} + #{value_text(of, plus, capabilities)}"
      true -> "#{name} − #{value_text(of, -plus, capabilities)}"
    end
  end

  defp than_text(of, number, capabilities), do: value_text(of, number, capabilities)

  defp now_text({:days, _days}, world, _capabilities) do
    date = Map.get_lazy(world, :date, fn -> DateTime.to_date(world.at) end)

    label =
      case Date.day_of_week(date) do
        1 -> "mon"
        2 -> "tue"
        3 -> "wed"
        4 -> "thu"
        5 -> "fri"
        6 -> "sat"
        7 -> "sun"
      end
      |> day_label()

    gettext("now: %{value}", value: label)
  end

  defp now_text(condition, world, capabilities) do
    case Rule.reads(condition) do
      [] ->
        gettext("now: %{value}", value: Clock.format_time(world.time))

      reads ->
        gettext("now: %{value}",
          value: Enum.map_join(reads, ", ", &read_text(world.values[&1], capabilities[&1]))
        )
    end
  end

  defp read_text(value, capability) when value == nil or capability == nil, do: gettext("unknown")
  defp read_text(value, capability), do: Capability.words(capability.kind, value)
end
