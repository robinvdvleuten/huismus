defmodule HuismusWeb.RuleComponents do
  @moduledoc """
  Shows a rule in words, with why each line holds or not. The overview shows
  saved rules with it, and the form what a rule would do before it is saved.
  """
  use HuismusWeb, :html

  alias Huismus.Rules.{Engine, Rule}
  alias HuismusWeb.Capability

  attr :id, :string, required: true
  attr :rule, Rule, required: true
  attr :memory, :map, default: nil, doc: "what the engine decided in `world`, nil when it is off"
  attr :world, :map, required: true
  attr :capabilities, :map, required: true, doc: "from `HuismusWeb.Capability.index/1`"

  def rule_lines(assigns) do
    ~H"""
    <ol id={@id} class="space-y-3 text-sm">
      <li
        :for={{line, number} <- Enum.with_index(@rule.lines, 1)}
        id={"#{@id}-#{line.id}"}
        class={["border-l-4 pl-3", line_class(@memory, line.id)]}
      >
        <.outcome
          text={"#{number}. #{set_text(@rule, line.set, @capabilities)}"}
          joined={joined(line.if)}
          wins={wins?(@memory, line.id)}
        />
        <ul class="mt-1 space-y-1">
          <li :for={why <- why(line, @memory, @world)} class="flex items-start gap-2">
            <.holds :if={@memory} holds={why.holds} />
            <span>
              {condition_text(why.if, @capabilities)}
              <span class="whitespace-nowrap text-base-content/70">
                ({now_text(why.if, @world, @capabilities)}<span :if={why.since}>, {gettext(
                  "since %{time}",
                  time: local_time(why.since)
                )}</span>)
              </span>
            </span>
          </li>
        </ul>
        <p :if={note = unknown_note(@memory, line.id)} class="mt-1 text-warning">{note}</p>
        <p :if={above = same_above(@rule, line)} class="mt-1 text-warning">
          {gettext("Never has its turn: line %{number} holds at the same times.", number: above)}
        </p>
      </li>
      <li id={"#{@id}-otherwise"} class={["border-l-4 pl-3", line_class(@memory, :otherwise)]}>
        <.outcome
          text={
            if @rule.otherwise,
              do: set_text(@rule, @rule.otherwise, @capabilities),
              else: gettext("Leave it as it is")
          }
          joined={gettext("otherwise")}
          wins={wins?(@memory, :otherwise)}
        />
      </li>
    </ol>
    """
  end

  attr :text, :string, required: true
  attr :joined, :string, required: true
  attr :wins, :boolean, required: true

  defp outcome(assigns) do
    ~H"""
    <p>
      <strong>{@text}</strong>
      <span class="text-base-content/70">{@joined}</span>
      <span :if={@wins} class="badge badge-primary badge-sm ml-1">{gettext("Now")}</span>
    </p>
    """
  end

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

  defp wins?(memory, id), do: memory != nil and memory.wanted.line == id

  defp line_class(memory, id),
    do: if(wins?(memory, id), do: "border-primary", else: "border-base-300")

  defp why(line, nil, world), do: Engine.explain(line, %{seen: %{}}, world)
  defp why(line, memory, world), do: Engine.explain(line, memory.lines[line.id], world)

  defp unknown_note(nil, _id), do: nil

  defp unknown_note(memory, id) do
    case memory.lines[id] do
      %{unknown_since: since, holds: true} when since != nil ->
        gettext("A value is unknown, so this line keeps holding for ten minutes from %{time}.",
          time: local_time(since)
        )

      _ ->
        nil
    end
  end

  defp same_above(rule, line) do
    first = Enum.find_index(rule.lines, &(&1.if == line.if))
    if Enum.at(rule.lines, first).id != line.id, do: first + 1
  end

  defp joined({:all, [_, _ | _]}), do: gettext("while all of these hold")
  defp joined({:any, [_, _ | _]}), do: gettext("while one of these holds")
  defp joined(_condition), do: gettext("while")

  @doc "What `rule` sets, such as \"Itho · Fan speed\"."
  def target_text(rule, capabilities),
    do: Enum.map_join(rule.keys, ", ", &capability_text({rule.device, &1}, capabilities))

  @doc "The values in `set` as text."
  def set_text(rule, set, capabilities) do
    Enum.map_join(rule.keys, ", ", fn key ->
      value_text({rule.device, key}, set[key], capabilities)
    end)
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
