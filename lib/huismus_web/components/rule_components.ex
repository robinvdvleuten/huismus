defmodule HuismusWeb.RuleComponents do
  @moduledoc """
  Shows a rule in words, with why each line holds or not. The overview shows
  saved rules with it, and the form what a rule would do before it is saved.
  """
  use HuismusWeb, :html

  alias Huismus.Rules.{Engine, Rule}
  alias HuismusWeb.Capability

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

    ~H"""
    <ol id={@id} class="space-y-3 text-sm">
      <li
        :for={{line, number} <- Enum.with_index(@rule.lines, 1)}
        id={"#{@id}-#{line.id}"}
        class={["border-l-4 pl-3", line_class(@memory, {@rule_id, line.id})]}
      >
        <p class="text-base-content/70">{number}. {joined(line.if)}</p>
        <ul class="mt-1 space-y-1">
          <li
            :for={why <- Engine.explain(line, @memory.lines[{@rule_id, line.id}], @known)}
            class="flex gap-2"
          >
            <.holds :if={@on} holds={why.holds} />
            <span>
              {condition_text(why.if, @capabilities)}
              <span class="whitespace-nowrap text-base-content/70">
                ({now_text(why.if, @known, @capabilities)}<span :if={why.since}>, {gettext(
                  "since %{time}",
                  time: local_time(why.since)
                )}</span>)
              </span>
            </span>
          </li>
        </ul>
        <p :for={alarm <- lost_alarms(line, @memory, @world)} class="mt-1 text-warning">
          {gettext("%{alarm} is not known now. It stays on until the device reports that it is off.",
            alarm: capability_text(alarm, @capabilities)
          )}
        </p>
        <p :if={note = unknown_note(@memory.lines[{@rule_id, line.id}])} class="mt-1 text-warning">
          {note}
        </p>
        <.settings
          set={line.set}
          by={{@rule_id, line.id}}
          rules={@rules}
          memory={@memory}
          capabilities={@capabilities}
        />
      </li>
      <li
        :if={@rule.otherwise != %{}}
        id={"#{@id}-otherwise"}
        class={["border-l-4 pl-3", line_class(@memory, {@rule_id, :otherwise})]}
      >
        <p class="text-base-content/70">{gettext("otherwise")}</p>
        <.settings
          set={@rule.otherwise}
          by={{@rule_id, :otherwise}}
          rules={@rules}
          memory={@memory}
          capabilities={@capabilities}
        />
      </li>
    </ol>
    """
  end

  attr :set, :map, required: true
  attr :by, :any, required: true
  attr :rules, :map, required: true
  attr :memory, :map, required: true
  attr :capabilities, :map, required: true

  defp settings(assigns) do
    ~H"""
    <ul class="mt-1 space-y-1">
      <li :for={{device, values} <- by_name(@set, @capabilities)}>
        <strong>{set_text(device, values, @capabilities)}</strong>
        <span :if={wins?(@memory, device, @by)} class="badge badge-primary badge-sm ml-1">
          {gettext("Now")}
        </span>
        <span :if={before = same_before(device, @by, @rules)} class="block text-warning">
          {gettext("Never has its turn: %{line} comes first at the same times.",
            line: by_text(before, elem(@by, 0), @rules)
          )}
        </span>
      </li>
    </ul>
    """
  end

  defp by_name(set, capabilities),
    do: Enum.sort_by(set, fn {device, _values} -> device_text(device, capabilities) end)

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
      time: local_time(since)
    )
  end

  defp unknown_note(_remembered), do: nil

  defp lost_alarms(line, memory, world) do
    for of <- Enum.uniq(Rule.reads(line.if)),
        of in memory.alarms and not is_map_key(world.values, of),
        do: of
  end

  # What always decides on `device` before the line `by` can, or nil.
  defp same_before(device, by, rules) do
    lines =
      for {id, %{on: true} = item} <- Enum.sort_by(rules, fn {_id, item} -> item.number end),
          line <- item.rule.lines ++ [%{id: :otherwise, if: :otherwise, set: item.rule.otherwise}],
          line.set[device],
          do: {{id, line.id}, line.if}

    with {_by, condition} <- List.keyfind(lines, by, 0),
         {first, _condition} when first != by <- List.keyfind(lines, condition, 1),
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

  defp line_text(id, item) do
    case item && Enum.find_index(item.rule.lines, &(&1.id == id)) do
      nil -> gettext("a line that is gone")
      index -> gettext("line %{number}", number: index + 1)
    end
  end

  defp joined({:all, [_, _ | _]}), do: gettext("while all of these hold")
  defp joined({:any, [_, _ | _]}), do: gettext("while one of these holds")
  defp joined(_condition), do: gettext("while")

  @doc "The devices of a rule, such as \"Fan, Curtain\"."
  def devices_text(rule, capabilities),
    do: rule |> Rule.devices() |> Enum.map_join(", ", &device_text(&1, capabilities))

  @doc "The name of a device."
  def device_text(device, capabilities) do
    Enum.find_value(capabilities, gettext("a device that is gone"), fn {{id, _key}, capability} ->
      if id == device, do: capability.device
    end)
  end

  @doc "What is set for a device, such as \"Fan · Fan speed 80 %\"."
  def set_text(device, values, capabilities) do
    texts =
      for {key, value} <- values, of = {device, key} do
        name = if capability = capabilities[of], do: "#{capability.name} "
        "#{name}#{value_text(of, value, capabilities)}"
      end

    "#{device_text(device, capabilities)} · #{Enum.join(texts, ", ")}"
  end

  defp capability_text(of, capabilities) do
    case capabilities[of] do
      nil -> gettext("a device that is gone")
      capability -> "#{capability.device} · #{capability.name}"
    end
  end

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
    gettext("%{what} is %{value}",
      what: capability_text(of, capabilities),
      value: value_text(of, value, capabilities)
    )
  end

  defp condition_text({:between, from, to}, _capabilities),
    do: gettext("It is between %{from} and %{to}", from: clock(from), to: clock(to))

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

  # What the condition looks at, as it is now.
  defp now_text(condition, world, capabilities) do
    case Rule.reads(condition) do
      [] ->
        gettext("now %{value}", value: clock(world.time))

      reads ->
        gettext("now %{value}",
          value: Enum.map_join(reads, ", ", &read_text(world.values[&1], capabilities[&1]))
        )
    end
  end

  defp read_text(value, capability) when value == nil or capability == nil, do: gettext("unknown")
  defp read_text(value, capability), do: Capability.format(capability.kind, value)

  defp clock(time), do: Calendar.strftime(time, "%H:%M")

  @doc "A moment on the clock on the wall, with its date when that is not today."
  def local_time(datetime) do
    local =
      datetime
      |> DateTime.to_naive()
      |> NaiveDateTime.to_erl()
      |> :calendar.universal_time_to_local_time()
      |> NaiveDateTime.from_erl!()

    today? = NaiveDateTime.to_date(local) == NaiveDateTime.to_date(NaiveDateTime.local_now())
    Calendar.strftime(local, if(today?, do: "%H:%M", else: "%-d %b %H:%M"))
  end
end
