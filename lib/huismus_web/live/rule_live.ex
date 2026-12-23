defmodule HuismusWeb.RuleLive do
  @moduledoc """
  The form to make or change one rule. Each part says what it does now, and
  the bar at the bottom what saving would change.
  """
  use HuismusWeb, :live_view

  import HuismusWeb.RuleComponents

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.{Engine, Rule, SavedRule}
  alias HuismusWeb.{Capability, RuleDraft}

  @impl true
  def mount(params, _session, socket) do
    if connected?(socket), do: Home.subscribe()
    title = if params["id"], do: gettext("Change rule"), else: gettext("New rule")
    socket = assign(socket, id: params["id"], failed: false, page_title: title)

    case draft(params["id"]) do
      {:ok, draft} ->
        {:ok, socket |> assign(draft: draft) |> load()}

      {:error, message} ->
        {:ok, socket |> put_flash(:error, message) |> push_navigate(to: ~p"/rules")}
    end
  end

  defp draft(nil), do: {:ok, RuleDraft.new()}

  defp draft(id) do
    with %{rule: %{} = json} <- saved(id),
         {:ok, rule} <- Rule.parse(json),
         {:ok, draft} <- RuleDraft.from_rule(rule, Capability.index(Home.devices())) do
      {:ok, draft}
    else
      %SavedRule{} -> {:error, gettext("That rule is gone.")}
      _ -> {:error, gettext("That rule cannot be changed on this page.")}
    end
  end

  # A new rule, also when the one with this id was deleted meanwhile.
  defp saved(id), do: Enum.find(Rules.list(), %SavedRule{}, &(to_string(&1.id) == id))

  @impl true
  def handle_info(_home_event, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("change", %{"rule" => params}, socket),
    do: {:noreply, change(socket, &RuleDraft.merge(&1, params))}

  def handle_event("recover", %{"rule" => params}, socket),
    do: {:noreply, change(socket, fn _new -> RuleDraft.recover(params) end)}

  def handle_event("add_line", _params, socket),
    do: {:noreply, change(socket, &RuleDraft.add_line/1)}

  def handle_event("delete_line", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_line(&1, line))}

  def handle_event("raise_line", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.raise_line(&1, line))}

  # Without a line it is about the otherwise.
  def handle_event("add_setting", params, socket),
    do: {:noreply, change(socket, &RuleDraft.add_setting(&1, params["line"]))}

  def handle_event("delete_setting", %{"setting" => setting} = params, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_setting(&1, params["line"], setting))}

  def handle_event("add_condition", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.add_condition(&1, line))}

  def handle_event("delete_condition", %{"line" => line, "condition" => condition}, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_condition(&1, line, condition))}

  def handle_event("save", %{"rule" => params}, socket) do
    socket = change(socket, &RuleDraft.merge(&1, params))

    with {:ok, json} <- RuleDraft.to_json(socket.assigns.draft, socket.assigns.capabilities),
         {:ok, saved} <- Rules.save(saved(socket.assigns.id), json) do
      {:noreply, push_navigate(socket, to: ~p"/rules#rule-#{saved.id}")}
    else
      # The preview says what is wrong.
      {:error, _reason} -> {:noreply, assign(socket, failed: true)}
    end
  end

  def handle_event("delete", _params, socket) do
    # Nothing to do when it was just deleted on another page.
    with %{id: id} = saved when id != nil <- saved(socket.assigns.id), do: Rules.delete(saved)
    {:noreply, push_navigate(socket, to: ~p"/rules")}
  end

  defp change(socket, fun),
    do: socket |> assign(draft: fun.(socket.assigns.draft), failed: false) |> load()

  defp load(socket) do
    devices = Home.devices()
    capabilities = Capability.index(devices)
    world = Rules.world(devices)

    assign(socket,
      capabilities: capabilities,
      known: Engine.known(world, Rules.memory()),
      preview: preview(socket.assigns, capabilities, world)
    )
  end

  # What the rules would decide with this one as it is now, next to what they
  # decide already. Or what is wrong with it, with the number of the line.
  defp preview(assigns, capabilities, world) do
    saved = saved(assigns.id)

    case RuleDraft.to_json(assigns.draft, capabilities) do
      {:ok, json} ->
        case Rules.check(saved, json) do
          :ok -> preview(saved, json, Rules.list(), world)
          {:error, reason} -> %{error: {wrong_line(saved, json), error_text(reason)}}
        end

      {:error, {reason, number}} ->
        %{error: {number, error_text(reason)}}

      {:error, reason} ->
        %{error: {nil, error_text(reason)}}
    end
  end

  defp preview(saved, json, list, world) do
    draft = %{saved | rule: json}

    changed =
      if saved.id,
        do: Enum.map(list, &if(&1.id == saved.id, do: draft, else: &1)),
        else: list ++ [draft]

    memory = Rules.memory()
    now = Engine.decide(Rules.running(changed), memory, world)
    rules = index(changed)

    %{
      rule_id: saved.id,
      rules: rules,
      before: Engine.decide(Rules.running(list), memory, world),
      now: now,
      whys:
        for(
          line <- rules[saved.id].rule.lines,
          into: %{},
          do: {line.id, Engine.explain(saved.id, line, now, world)}
        )
    }
  end

  # The line that is also wrong without the others, or nil.
  defp wrong_line(saved, json) do
    index =
      Enum.find_index(json["lines"], fn line ->
        json = json |> Map.put("lines", [line]) |> Map.delete("otherwise")
        Rules.check(saved, json) != :ok
      end)

    index && index + 1
  end

  defp error_text(:incomplete), do: gettext("Fill in the empty fields.")
  defp error_text(:until), do: gettext("It would end before it starts. Check “until”.")

  defp error_text(:no_margin) do
    gettext(
      "A measurement moves all the time. Let “until” differ from the first value, so the device does not keep switching."
    )
  end

  defp error_text(:out_of_range), do: gettext("The device cannot take one of these values.")
  defp error_text(:twice), do: gettext("The same thing is set twice.")

  defp error_text(:circle) do
    gettext("What a line sets would change whether it holds, so it could keep switching.")
  end

  defp error_text({:invalid, "between"}), do: gettext("The two times are the same.")
  defp error_text({:invalid, "lines"}), do: gettext("Add a line.")
  defp error_text(reason), do: gettext("Not possible: %{reason}", reason: inspect(reason))

  defp error_at({nil, text}), do: text
  defp error_at({:otherwise, text}), do: gettext("Otherwise: %{text}", text: text)

  defp error_at({number, text}),
    do: gettext("Line %{number}: %{text}", number: number, text: text)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:rules}>
      <.header>{@page_title}</.header>
      <form
        id="rule-form"
        phx-change="change"
        phx-submit="save"
        phx-auto-recover="recover"
        class="space-y-6 [&_.fieldset]:mb-0 [&_.fieldset]:p-0 [&_:is(input,select,button)]:scroll-mb-40"
      >
        <input type="hidden" name="rule[draft]" value={RuleDraft.to_text(@draft)} />
        <p class="text-sm text-base-content/70">
          {gettext("Each device follows the first line that holds.")}
        </p>
        <fieldset
          :for={{line, index} <- Enum.with_index(@draft["lines"])}
          id={"line-#{line["id"]}"}
          class="space-y-2 rounded-box border border-base-300 p-4"
        >
          <legend class="px-1 text-sm font-semibold">
            {gettext("Line %{number}", number: index + 1)}
          </legend>
          <div class="text-sm font-semibold">
            <span :if={length(line["conditions"]) < 2}>{gettext("While")}</span>
            <.input
              :if={length(line["conditions"]) > 1}
              id={"line-#{line["id"]}-match"}
              name={"rule[lines][#{line["id"]}][match]"}
              type="select"
              class="select"
              options={[
                {gettext("While all of these hold"), "all"},
                {gettext("While one of these holds"), "any"}
              ]}
              value={line["match"]}
              aria-label={gettext("How many must hold")}
            />
          </div>
          <.condition
            :for={{condition, index} <- Enum.with_index(line["conditions"])}
            line={line}
            condition={condition}
            why={why(@preview, line["id"], index)}
            world={@known}
            capabilities={@capabilities}
          />
          <button
            type="button"
            class="btn btn-sm"
            phx-click="add_condition"
            phx-value-line={line["id"]}
          >
            {gettext("Add condition")}
          </button>
          <p class="pt-2 text-sm font-semibold">{gettext("Set")}</p>
          <.setting
            :for={setting <- line["settings"]}
            setting={setting}
            name={"rule[lines][#{line["id"]}][settings]"}
            line={line["id"]}
            only={length(line["settings"]) == 1}
            preview={@preview}
            capabilities={@capabilities}
          />
          <button
            type="button"
            class="btn btn-sm"
            phx-click="add_setting"
            phx-value-line={line["id"]}
          >
            {gettext("Add device")}
          </button>
          <.warning :if={error = error_of(@preview, index + 1)}>{error}</.warning>
          <div
            :if={length(@draft["lines"]) > 1}
            class="flex flex-wrap justify-end gap-2 border-t border-base-300 pt-2"
          >
            <button
              :if={index > 0}
              type="button"
              class="btn btn-sm btn-ghost"
              phx-click="raise_line"
              phx-value-line={line["id"]}
            >
              {gettext("Move up")}
            </button>
            <button
              type="button"
              class="btn btn-sm btn-ghost"
              phx-click="delete_line"
              phx-value-line={line["id"]}
            >
              {gettext("Delete line")}
            </button>
          </div>
        </fieldset>
        <button type="button" class="btn btn-soft" phx-click="add_line">{gettext("Add line")}</button>
        <fieldset id="otherwise" class="space-y-2 rounded-box border border-base-300 p-4">
          <legend class="px-1 text-sm font-semibold">{gettext("Otherwise")}</legend>
          <p class="text-sm text-base-content/70">
            {if @draft["otherwise"] == [],
              do: gettext("When no line holds, every device is left as it is."),
              else: gettext("Counts for a device when no line of any rule sets it.")}
          </p>
          <.setting
            :for={setting <- @draft["otherwise"]}
            setting={setting}
            name="rule[otherwise]"
            only={false}
            preview={@preview}
            capabilities={@capabilities}
          />
          <button type="button" class="btn btn-sm" phx-click="add_setting">
            {gettext("Add device")}
          </button>
          <.warning :if={error = error_of(@preview, :otherwise)}>{error}</.warning>
        </fieldset>
        <div class="sticky bottom-0 z-10 -mx-4 space-y-2 border-t border-base-300 bg-base-100 px-4 py-3 text-sm sm:mx-0 sm:px-0">
          <div id="rule-preview" aria-live="polite">
            <p :if={error = @preview[:error]} id="rule-error" role={@failed && "alert"}>
              {error_at(error)}
            </p>
            <%= if @preview[:rules] do %>
              <p :for={text <- preview_texts(@preview, @capabilities)}>{text}</p>
            <% end %>
          </div>
          <div class="flex gap-2">
            <.button variant="primary" phx-disable-with={gettext("Saving")}>{gettext("Save")}</.button>
            <.button
              navigate={if @id, do: ~p"/rules#rule-#{@id}", else: ~p"/rules"}
              class="btn btn-ghost"
            >{gettext("Cancel")}</.button>
            <button
              :if={@id}
              type="button"
              id="delete-rule"
              phx-click="delete"
              data-confirm={
                gettext(
                  "Delete this rule? Its devices stay as they are, unless another rule sets them."
                )
              }
              class="btn btn-ghost ml-auto"
            >
              {gettext("Delete")}
            </button>
          </div>
        </div>
      </form>
    </Layouts.app>
    """
  end

  defp why(%{whys: whys, rules: rules, rule_id: id}, line, index),
    do: if(rules[id].on, do: Enum.at(whys[line], index))

  defp why(_wrong, _line, _index), do: nil

  # A field that is still empty shows that itself.
  defp error_of(%{error: {part, text}}, part), do: text
  defp error_of(_preview, _part), do: nil

  defp preview_texts(%{rule_id: rule_id, rules: rules} = preview, capabilities) do
    sets =
      for {device, %{by: by, set: set}} <- preview.now.devices,
          set != nil and not match?(%{by: ^by, set: ^set}, preview.before.devices[device]),
          do: gettext("Saving sets %{what}.", what: set_text(device, set, capabilities))

    # Else it looks as if the rule does not work.
    others =
      for device <- Rule.devices(rules[rule_id].rule),
          %{by: {other, _line} = by} when other != rule_id <- [preview.now.devices[device]] do
        gettext("%{device} now follows %{line}.",
          device: device_text(device, capabilities),
          line: by_text(by, rule_id, rules)
        )
      end

    cond do
      not rules[rule_id].on -> [gettext("This rule is off.")]
      sets == [] -> [gettext("Saving changes nothing now.") | others]
      true -> sets ++ others
    end
  end

  attr :setting, :map, required: true
  attr :name, :string, required: true
  attr :line, :string, default: nil, doc: "its id, or nil for the otherwise"
  attr :only, :boolean, required: true
  attr :preview, :map, required: true
  attr :capabilities, :map, required: true

  defp setting(assigns) do
    chosen = RuleDraft.chosen(assigns.setting["of"], assigns.capabilities)

    assigns =
      assign(assigns,
        id: "setting-#{assigns.setting["id"]}",
        name: "#{assigns.name}[#{assigns.setting["id"]}]",
        kind: chosen && chosen.kind
      )

    ~H"""
    <div id={@id} class="grid gap-2 border-l-4 border-base-300 pl-3 text-sm">
      <.input
        id={"#{@id}-of"}
        name={"#{@name}[of]"}
        type="select"
        class={long_select()}
        prompt={gettext("Choose a device")}
        options={options(@capabilities, & &1.kind.settable)}
        value={@setting["of"]}
        aria-label={gettext("What to set")}
        required
      />
      <div class="flex flex-wrap items-center gap-2">
        <span :if={@kind}>{gettext("to")}</span>
        <.value
          :if={@kind}
          id={"#{@id}-value"}
          name={"#{@name}[value]"}
          value={@setting["value"]}
          kind={@kind}
          label={gettext("Set to")}
        />
        <.turn
          :if={@kind && @preview[:rules]}
          device={elem(RuleDraft.of(@setting["of"]), 0)}
          by={{@preview.rule_id, @line || :otherwise}}
          rules={@preview.rules}
          memory={@preview.now}
        />
        <button
          :if={!@only}
          type="button"
          class="btn btn-sm btn-ghost ml-auto"
          phx-click="delete_setting"
          phx-value-line={@line}
          phx-value-setting={@setting["id"]}
          aria-label={gettext("Delete device")}
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </div>
    """
  end

  attr :line, :map, required: true
  attr :condition, :map, required: true
  attr :why, :map, required: true, doc: "whether it holds now, or nil"
  attr :world, :map, required: true
  attr :capabilities, :map, required: true

  defp condition(assigns) do
    %{line: line, condition: condition, capabilities: capabilities} = assigns
    chosen = RuleDraft.chosen(condition["of"], capabilities)

    assigns =
      assign(assigns,
        id: "condition-#{condition["id"]}",
        name: "rule[lines][#{line["id"]}][conditions][#{condition["id"]}]",
        kind: chosen && chosen.kind,
        other: RuleDraft.other(condition, capabilities),
        others: if(chosen, do: other_options(condition["of"], chosen, capabilities), else: [])
      )

    ~H"""
    <div id={@id} class="space-y-2 border-l-4 border-base-300 pl-3 text-sm">
      <div class="flex items-center gap-2">
        <div class="min-w-0 flex-1">
          <.input
            id={"#{@id}-of"}
            name={"#{@name}[of]"}
            type="select"
            class={long_select()}
            prompt={gettext("Choose what to look at")}
            options={condition_options(@capabilities, @line)}
            value={@condition["of"]}
            aria-label={gettext("What to look at")}
            required
          />
        </div>
        <button
          :if={length(@line["conditions"]) > 1}
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click="delete_condition"
          phx-value-line={@line["id"]}
          phx-value-condition={@condition["id"]}
          aria-label={gettext("Delete condition")}
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
      <div :if={@kind || @condition["of"] == "time"} class="flex flex-wrap items-center gap-2">
        <%= cond do %>
          <% @condition["of"] == "time" -> %>
            <span>{gettext("is between")}</span>
            <.input
              id={"#{@id}-from"}
              name={"#{@name}[from]"}
              type="time"
              class="input w-32"
              value={@condition["from"]}
              aria-label={gettext("From")}
              required
            />
            <span>{gettext("and")}</span>
            <.input
              id={"#{@id}-to"}
              name={"#{@name}[to]"}
              type="time"
              class="input w-32"
              value={@condition["to"]}
              aria-label={gettext("To")}
              required
            />
          <% @kind.type == :number -> %>
            <.input
              id={"#{@id}-compare"}
              name={"#{@name}[compare]"}
              type="select"
              class="select w-auto"
              options={[{gettext("is above"), "above"}, {gettext("is below"), "below"}]}
              value={@condition["compare"]}
              aria-label={gettext("Above or below")}
            />
            <span :if={@other != ""}>{other_name(@other, @capabilities)} +</span>
            <.value
              id={"#{@id}-than"}
              name={"#{@name}[than]"}
              value={@condition["than"]}
              kind={%{@kind | min: nil, max: nil}}
              label={gettext("Value")}
            />
            <%!-- Together, so that on a phone the words stay with their value. --%>
            <div class="flex flex-wrap items-center gap-2">
              <span>
                {if @condition["compare"] == "below",
                  do: gettext("until above"),
                  else: gettext("until below")}
              </span>
              <span :if={@other != ""}>{other_name(@other, @capabilities)} +</span>
              <.value
                id={"#{@id}-until"}
                name={"#{@name}[until]"}
                value={@condition["until"]}
                kind={%{@kind | min: nil, max: nil}}
                label={gettext("Until")}
              />
            </div>
          <% true -> %>
            <span>{gettext("is")}</span>
            <.value
              id={"#{@id}-value"}
              name={"#{@name}[value]"}
              value={@condition["value"]}
              kind={@kind}
              label={gettext("Value")}
            />
        <% end %>
      </div>
      <div class="flex flex-wrap items-center justify-between gap-x-4">
        <.now
          :if={@kind || @condition["of"] == "time"}
          of={if @kind, do: RuleDraft.of(@condition["of"]), else: "time"}
          why={@why}
          world={@world}
          capabilities={@capabilities}
        />
        <details
          :if={@kind}
          id={"#{@id}-more"}
          class="open:w-full"
          open={@other != "" or @condition["minutes"] not in ["", "0"]}
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary class="cursor-pointer py-1">{gettext("More options")}</summary>
          <div class="space-y-2 pt-1">
            <div class="flex flex-wrap items-center gap-2">
              <span>{gettext("for at least")}</span>
              <%!-- Any step, as the browser cannot point at an error in what is closed. --%>
              <.input
                id={"#{@id}-minutes"}
                name={"#{@name}[minutes]"}
                type="number"
                class="input w-20"
                step="any"
                placeholder="0"
                value={@condition["minutes"]}
                aria-label={gettext("For at least, in minutes")}
                phx-debounce="300"
              />
              <span>{gettext("minutes")}</span>
            </div>
            <.input
              :if={@others != []}
              id={"#{@id}-other"}
              name={"#{@name}[other]"}
              type="select"
              class={long_select()}
              label={gettext("Compare with")}
              prompt={gettext("a fixed value")}
              options={@others}
              value={@other}
            />
          </div>
        </details>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :name, :string, required: true
  attr :value, :string, required: true
  attr :kind, :map, required: true
  attr :label, :string, required: true

  defp value(%{kind: %{type: :number}} = assigns) do
    ~H"""
    <span class="flex items-center gap-1">
      <.input
        id={@id}
        name={@name}
        type="number"
        class="input w-20"
        min={Capability.to_input(@kind, @kind.min)}
        max={Capability.to_input(@kind, @kind.max)}
        step="any"
        value={@value}
        aria-label={@label}
        phx-debounce="300"
        required
      />
      <span>{Capability.unit(@kind)}</span>
    </span>
    """
  end

  defp value(assigns) do
    ~H"""
    <.input
      id={@id}
      name={@name}
      type="select"
      class="select w-auto"
      prompt={gettext("Choose")}
      options={value_options(@kind)}
      value={@value}
      aria-label={@label}
      required
    />
    """
  end

  defp value_options(%{type: :boolean} = kind),
    do: for(value <- [true, false], do: {Capability.words(kind, value), to_string(value)})

  defp value_options(%{type: :enum, values: values}), do: values

  defp condition_options(capabilities, line) do
    set = Enum.map(line["settings"], & &1["of"])
    of_devices = Map.reject(capabilities, fn {of, _} -> RuleDraft.option(of) in set end)
    [{gettext("The time"), "time"} | options(of_devices, fn _capability -> true end)]
  end

  # Only what is measured in the same unit can be compared.
  defp other_options(of, %{kind: kind}, capabilities) do
    capabilities
    |> Map.reject(fn {other, _} -> RuleDraft.option(other) == of end)
    |> options(&RuleDraft.comparable?(kind, &1.kind))
  end

  defp other_name(other, capabilities) do
    case RuleDraft.chosen(other, capabilities) do
      nil -> gettext("a device that is gone")
      capability -> capability.option
    end
  end

  # Without the look of its own that daisyUI gives a select in Chrome, as a long
  # name then runs through the arrow.
  defp long_select, do: "w-full select appearance-none"

  # By area. Texts are left out, as nothing says what they can be.
  defp options(capabilities, fits?) do
    options =
      for {of, capability} <- capabilities,
          capability.kind.type != :string and fits?.(capability),
          do: {capability.area, {capability.option, RuleDraft.option(of)}}

    {without, within} =
      options |> Enum.sort() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.pop(nil, [])

    cond do
      within == %{} -> without
      without == [] -> Enum.sort(within)
      true -> Enum.sort(within) ++ [{gettext("No area"), without}]
    end
  end
end
