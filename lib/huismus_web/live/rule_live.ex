defmodule HuismusWeb.RuleLive do
  @moduledoc """
  The form to make or change one rule. Backed by the embedded Ecto schema
  `HuismusWeb.RuleDraft` with `to_form/2` and `inputs_for`. Each part says
  what it does now, and the bar at the bottom says what saving would change.
  """
  use HuismusWeb, :live_view

  import HuismusWeb.RuleComponents

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.{Engine, Rule, Runner, SavedRule}
  alias HuismusWeb.{Capability, RuleDraft}

  @impl true
  def mount(params, _session, socket) do
    if connected?(socket), do: Home.subscribe()
    title = if params["id"], do: gettext("Change rule"), else: gettext("New rule")
    socket = assign(socket, id: params["id"], failed: false, page_title: title)

    case draft(params["id"]) do
      {:ok, draft} ->
        {:ok, socket |> assign_draft(draft) |> load()}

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
    do: {:noreply, change(socket, &RuleDraft.apply_params(&1, params))}

  def handle_event("add_line", _params, socket),
    do: {:noreply, change(socket, &RuleDraft.add_line/1)}

  def handle_event("delete_line", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_line(&1, line))}

  def handle_event("raise_line", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.raise_line(&1, line))}

  def handle_event("add_setting", params, socket),
    do: {:noreply, change(socket, &RuleDraft.add_setting(&1, params["line"]))}

  def handle_event("delete_setting", %{"setting" => setting} = params, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_setting(&1, params["line"], setting))}

  def handle_event("add_condition", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.add_condition(&1, line))}

  def handle_event("delete_condition", %{"line" => line, "condition" => condition}, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_condition(&1, line, condition))}

  def handle_event("set_kind", %{"kind" => kind}, socket) when kind in ["while", "when"],
    do: {:noreply, change(socket, &RuleDraft.set_kind(&1, kind))}

  def handle_event("add_guard", _params, socket),
    do: {:noreply, change(socket, &RuleDraft.add_guard/1)}

  def handle_event("delete_guard", %{"condition" => guard}, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_guard(&1, guard))}

  def handle_event("add_action", _params, socket),
    do: {:noreply, change(socket, &RuleDraft.add_action/1)}

  def handle_event("delete_action", %{"setting" => action}, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_action(&1, action))}

  def handle_event("save", %{"rule" => params}, socket) do
    socket = change(socket, &RuleDraft.apply_params(&1, params))

    with {:ok, json} <- RuleDraft.to_json(socket.assigns.draft, socket.assigns.capabilities),
         {:ok, saved} <- Rules.save(saved(socket.assigns.id), json) do
      {:noreply, push_navigate(socket, to: ~p"/rules#rule-#{saved.id}")}
    else
      # The preview says what is wrong.
      {:error, _errors} -> {:noreply, assign(socket, failed: true)}
    end
  end

  def handle_event("delete", _params, socket) do
    # Nothing to do when it was just deleted on another page.
    with %{id: id} = saved when id != nil <- saved(socket.assigns.id), do: Rules.delete(saved)
    {:noreply, push_navigate(socket, to: ~p"/rules")}
  end

  defp change(socket, fun),
    do: socket |> assign_draft(fun.(socket.assigns.draft)) |> assign(failed: false) |> load()

  defp assign_draft(socket, draft) do
    assign(socket, draft: draft, form: to_form(RuleDraft.changeset(draft), as: :rule))
  end

  defp load(socket) do
    devices = Home.devices()
    capabilities = Capability.index(devices)
    world = Rules.world(devices)

    assign(socket,
      capabilities: capabilities,
      has_events?: Enum.any?(capabilities, fn {_of, c} -> c.kind.type == :event end),
      known: Engine.known(world, Runner.memory()),
      preview: preview(socket.assigns, capabilities, world)
    )
  end

  defp preview(assigns, capabilities, world) do
    saved = saved(assigns.id)

    with {:ok, json} <- RuleDraft.to_json(assigns.draft, capabilities),
         :ok <- Rules.check(saved, json) do
      preview_ok(saved, json, Rules.list(), world)
    else
      {:error, errors} -> %{errors: format_errors(errors, assigns.draft)}
    end
  end

  defp preview_ok(saved, json, list, world) do
    draft = %{saved | rule: json}

    changed =
      if saved.id,
        do: Enum.map(list, &if(&1.id == saved.id, do: draft, else: &1)),
        else: list ++ [draft]

    memory = Runner.memory()
    now = Engine.decide(Rules.running(changed), memory, world)
    rules = index(changed)
    item = rules[saved.id]

    whys =
      if item.rule.kind == :while do
        for line <- item.rule.lines,
            into: %{},
            do: {line.id, Engine.explain(saved.id, line, now, world)}
      else
        %{guards: Engine.explain_condition(item.rule.if, now, world)}
      end

    %{
      rule_id: saved.id,
      rules: rules,
      before: Engine.decide(Rules.running(list), memory, world),
      now: now,
      whys: whys
    }
  end

  defp format_errors(errors, draft) do
    line_numbers =
      draft.lines |> Enum.with_index(1) |> Map.new(fn {line, n} -> {line.id, n} end)

    Enum.map(errors, fn {path, reason} ->
      part =
        case {path, reason} do
          {_, :incomplete} -> nil
          {[:line, line_id | _], _} -> {:line, line_id, line_numbers[line_id]}
          {[:otherwise | _], _} -> :otherwise
          _ -> nil
        end

      {part, error_text(reason), reason}
    end)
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
  defp error_text({:invalid, "days"}), do: gettext("Choose at least one day.")
  defp error_text({:invalid, "lines"}), do: gettext("Add a line.")

  defp error_text(:no_location),
    do:
      gettext(
        "Set your location under Settings (or HUISMUS_LATITUDE and HUISMUS_LONGITUDE) to use sunrise or sunset."
      )

  defp error_text(:not_a_state), do: gettext("A button press is a moment, not a state.")
  defp error_text(:not_an_event), do: gettext("Choose a button or event capability.")
  defp error_text(:not_toggleable), do: gettext("Only a boolean switch can be toggled.")
  defp error_text(:not_in_when), do: gettext("A duration cannot be used in a button rule.")
  defp error_text(reason), do: gettext("Not possible: %{reason}", reason: inspect(reason))

  defp error_at({nil, text, _reason}), do: text
  defp error_at({:otherwise, text, _reason}), do: gettext("Otherwise: %{text}", text: text)

  defp error_at({{:line, _id, number}, text, _reason}),
    do: gettext("Line %{number}: %{text}", number: number, text: text)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:rules} active_alarms={@active_alarms}>
      <.header>{@page_title}</.header>
      <.form
        for={@form}
        id="rule-form"
        phx-change="change"
        phx-submit="save"
        class="space-y-6 [&_.fieldset]:mb-0 [&_.fieldset]:p-0 [&_:is(input,select,button)]:scroll-mb-40"
      >
        <div
          :if={@id == nil and @has_events?}
          id="rule-kind-switcher"
          class="flex flex-wrap gap-2"
          role="group"
          aria-label={gettext("Rule type")}
        >
          <button
            id="rule-kind-while"
            type="button"
            phx-click="set_kind"
            phx-value-kind="while"
            aria-pressed={to_string(@draft.kind == "while")}
            class={[
              "btn btn-sm",
              if(@draft.kind == "while", do: "btn-primary btn-soft", else: "btn-ghost")
            ]}
          >
            {gettext("While a condition holds")}
          </button>
          <button
            id="rule-kind-when"
            type="button"
            phx-click="set_kind"
            phx-value-kind="when"
            aria-pressed={to_string(@draft.kind == "when")}
            class={[
              "btn btn-sm",
              if(@draft.kind == "when", do: "btn-primary btn-soft", else: "btn-ghost")
            ]}
          >
            {gettext("When a button is pressed")}
          </button>
        </div>
        <input type="hidden" name={@form[:kind].name} value={@draft.kind} />

        <%= if @draft.kind == "when" do %>
          <fieldset id="when-trigger" class="space-y-2 rounded-box border border-base-300 p-4">
            <legend class="px-1 text-sm font-semibold">{gettext("When")}</legend>
            <div class="grid gap-2 sm:grid-cols-2">
              <.input
                field={@form[:on_of]}
                id="when-on-of"
                type="select"
                class={long_select()}
                prompt={gettext("Choose a button")}
                options={event_options(@capabilities)}
                aria-label={gettext("Trigger button")}
                required
              />
              <% trigger_cap = RuleDraft.chosen(@draft.on_of, @capabilities) %>
              <.input
                :if={trigger_cap && trigger_cap.kind.type == :event}
                field={@form[:on_event]}
                id="when-on-event"
                type="select"
                class="select w-full appearance-none"
                prompt={gettext("Choose an event")}
                options={event_value_options(trigger_cap.kind)}
                aria-label={gettext("Trigger event")}
                required
              />
            </div>
          </fieldset>

          <fieldset id="when-guards" class="space-y-2 rounded-box border border-base-300 p-4">
            <legend class="px-1 text-sm font-semibold">{gettext("Only if")}</legend>
            <p class="text-sm text-base-content/70">
              {if @draft.guards == [],
                do: gettext("Optional: leave empty to run every time."),
                else: gettext("The button runs this rule only while these hold.")}
            </p>
            <.input
              :if={length(@draft.guards) > 1}
              field={@form[:guard_match]}
              id="when-guard-match"
              type="select"
              class="select"
              options={[
                {gettext("All of these hold"), "all"},
                {gettext("One of these holds"), "any"}
              ]}
              aria-label={gettext("How many must hold")}
            />
            <.inputs_for :let={cond_f} field={@form[:guards]}>
              <.condition
                line={%{id: "guards", conditions: @draft.guards, settings: []}}
                form={cond_f}
                why={guard_why(@preview, cond_f.index)}
                world={@known}
                capabilities={@capabilities}
                allow_lasts={false}
                delete_event="delete_guard"
                can_delete={true}
              />
            </.inputs_for>
            <button
              id="add-guard"
              type="button"
              class="btn btn-sm"
              phx-click="add_guard"
            >
              {gettext("Add condition")}
            </button>
          </fieldset>

          <fieldset id="when-actions" class="space-y-2 rounded-box border border-base-300 p-4">
            <legend class="px-1 text-sm font-semibold">{gettext("Do")}</legend>
            <.inputs_for :let={setting_f} field={@form[:actions]}>
              <.setting
                form={setting_f}
                only={length(@draft.actions) == 1}
                preview={@preview}
                capabilities={@capabilities}
                allow_toggle={true}
                delete_event="delete_action"
              />
            </.inputs_for>
            <button
              id="add-action"
              type="button"
              class="btn btn-sm"
              phx-click="add_action"
            >
              {gettext("Add device")}
            </button>
          </fieldset>
        <% else %>
          <p class="text-sm text-base-content/70">
            {gettext("Each device follows the first line that holds.")}
          </p>
          <.inputs_for :let={line_f} field={@form[:lines]}>
            <% line = line_f.data %>
            <fieldset
              id={"line-#{line.id}"}
              class="space-y-2 rounded-box border border-base-300 p-4"
            >
              <input type="hidden" name={line_f[:id].name} value={line.id} />
              <legend class="px-1 text-sm font-semibold">
                {gettext("Line %{number}", number: line_f.index + 1)}
              </legend>
              <div class="text-sm font-semibold">
                <span :if={length(line.conditions) < 2}>{gettext("While")}</span>
                <.input
                  :if={length(line.conditions) > 1}
                  field={line_f[:match]}
                  id={"line-#{line.id}-match"}
                  type="select"
                  class="select"
                  options={[
                    {gettext("While all of these hold"), "all"},
                    {gettext("While one of these holds"), "any"}
                  ]}
                  aria-label={gettext("How many must hold")}
                />
              </div>
              <.inputs_for :let={cond_f} field={line_f[:conditions]}>
                <.condition
                  line={line}
                  form={cond_f}
                  why={why(@preview, line.id, cond_f.index)}
                  world={@known}
                  capabilities={@capabilities}
                />
              </.inputs_for>
              <button
                type="button"
                class="btn btn-sm"
                phx-click="add_condition"
                phx-value-line={line.id}
              >
                {gettext("Add condition")}
              </button>
              <p class="pt-2 text-sm font-semibold">{gettext("Set")}</p>
              <.inputs_for :let={setting_f} field={line_f[:settings]}>
                <.setting
                  form={setting_f}
                  line={line.id}
                  only={length(line.settings) == 1}
                  preview={@preview}
                  capabilities={@capabilities}
                />
              </.inputs_for>
              <button
                type="button"
                class="btn btn-sm"
                phx-click="add_setting"
                phx-value-line={line.id}
              >
                {gettext("Add device")}
              </button>
              <.warning :if={error = line_error(@preview, line.id)}>{error}</.warning>
              <div
                :if={length(@draft.lines) > 1}
                class="flex flex-wrap justify-end gap-2 border-t border-base-300 pt-2"
              >
                <button
                  :if={line_f.index > 0}
                  type="button"
                  class="btn btn-sm btn-ghost"
                  phx-click="raise_line"
                  phx-value-line={line.id}
                >
                  {gettext("Move up")}
                </button>
                <button
                  type="button"
                  class="btn btn-sm btn-ghost"
                  phx-click="delete_line"
                  phx-value-line={line.id}
                >
                  {gettext("Delete line")}
                </button>
              </div>
            </fieldset>
          </.inputs_for>
          <button type="button" class="btn btn-soft" phx-click="add_line">{gettext("Add line")}</button>
          <fieldset id="otherwise" class="space-y-2 rounded-box border border-base-300 p-4">
            <legend class="px-1 text-sm font-semibold">{gettext("Otherwise")}</legend>
            <p class="text-sm text-base-content/70">
              {if @draft.otherwise == [],
                do: gettext("When no line holds, every device is left as it is."),
                else: gettext("Counts for a device when no line of any rule sets it.")}
            </p>
            <.inputs_for :let={setting_f} field={@form[:otherwise]}>
              <.setting
                form={setting_f}
                only={false}
                preview={@preview}
                capabilities={@capabilities}
              />
            </.inputs_for>
            <button type="button" class="btn btn-sm" phx-click="add_setting">
              {gettext("Add device")}
            </button>
            <.warning :if={error = otherwise_error(@preview)}>{error}</.warning>
          </fieldset>
        <% end %>
        <div class="sticky bottom-0 z-10 -mx-4 space-y-2 border-t border-base-300 bg-base-100 px-4 py-3 text-sm sm:mx-0 sm:px-0">
          <div id="rule-preview" aria-live="polite">
            <p :if={error = primary_error(@preview)} id="rule-error" role={@failed && "alert"}>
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
      </.form>
    </Layouts.app>
    """
  end

  defp why(%{whys: whys, rules: rules, rule_id: id}, line, index),
    do: if(rules[id].on, do: Enum.at(whys[line], index))

  defp why(_wrong, _line, _index), do: nil

  defp primary_error(%{errors: [first | _]}), do: first
  defp primary_error(_preview), do: nil

  # Empty fields show themselves; inline warnings highlight semantic problems.
  defp line_error(%{errors: errors}, line_id) do
    Enum.find_value(errors, fn
      {{:line, ^line_id, _number}, text, reason} when reason != :incomplete -> text
      _ -> nil
    end)
  end

  defp line_error(_preview, _line_id), do: nil

  defp otherwise_error(%{errors: errors}) do
    Enum.find_value(errors, fn
      {:otherwise, text, reason} when reason != :incomplete -> text
      _ -> nil
    end)
  end

  defp otherwise_error(_preview), do: nil

  defp guard_why(%{whys: %{guards: guards}}, index), do: Enum.at(guards, index)
  defp guard_why(_preview, _index), do: nil

  defp preview_texts(%{rule_id: rule_id, rules: rules} = preview, capabilities) do
    item = rules[rule_id]

    if item.rule.kind == :when do
      if item.on do
        [trigger_text(item.rule.on, capabilities) <> "."]
      else
        [gettext("This rule is off.")]
      end
    else
      sets =
        for {device, %{by: by, set: set}} <- preview.now.devices,
            set != nil and not match?(%{by: ^by, set: ^set}, preview.before.devices[device]),
            do: gettext("Saving sets %{what}.", what: set_text(device, set, capabilities))

      # Else it looks as if the rule does not work.
      others =
        for device <- Rule.devices(item.rule),
            %{by: {other, _line} = by} when other != rule_id <- [preview.now.devices[device]] do
          gettext("%{device} now follows %{line}.",
            device: device_text(device, capabilities),
            line: by_text(by, rule_id, rules)
          )
        end

      cond do
        not item.on -> [gettext("This rule is off.")]
        sets == [] -> [gettext("Saving changes nothing now.") | others]
        true -> sets ++ others
      end
    end
  end

  attr :form, Phoenix.HTML.Form, required: true
  attr :line, :string, default: nil, doc: "its id, or nil for the otherwise"
  attr :only, :boolean, required: true
  attr :preview, :map, required: true
  attr :capabilities, :map, required: true
  attr :allow_toggle, :boolean, default: false
  attr :delete_event, :string, default: "delete_setting"

  defp setting(assigns) do
    setting = assigns.form.data
    chosen = RuleDraft.chosen(setting.of, assigns.capabilities)

    assigns =
      assign(assigns,
        setting: setting,
        id: "setting-#{setting.id}",
        kind: chosen && chosen.kind
      )

    ~H"""
    <div id={@id} class="grid gap-2 border-l-4 border-base-300 pl-3 text-sm">
      <input type="hidden" name={@form[:id].name} value={@setting.id} />
      <.input
        field={@form[:of]}
        id={"#{@id}-of"}
        type="select"
        class={long_select()}
        prompt={gettext("Choose a device")}
        options={options(@capabilities, & &1.kind.settable)}
        aria-label={gettext("What to set")}
        required
      />
      <div class="flex flex-wrap items-center gap-2">
        <span :if={@kind}>{gettext("to")}</span>
        <.value
          :if={@kind}
          id={"#{@id}-value"}
          field={@form[:value]}
          kind={@kind}
          label={gettext("Set to")}
          allow_toggle={@allow_toggle}
        />
        <.turn
          :if={@kind && !@allow_toggle && @preview[:rules]}
          device={elem(RuleDraft.of(@setting.of), 0)}
          by={{@preview.rule_id, @line || :otherwise}}
          rules={@preview.rules}
          memory={@preview.now}
        />
        <button
          :if={!@only}
          type="button"
          class="btn btn-sm btn-ghost ml-auto"
          phx-click={@delete_event}
          phx-value-line={@line}
          phx-value-setting={@setting.id}
          aria-label={gettext("Delete device")}
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </div>
    """
  end

  attr :line, :map, required: true
  attr :form, Phoenix.HTML.Form, required: true
  attr :why, :map, required: true, doc: "whether it holds now, or nil"
  attr :world, :map, required: true
  attr :capabilities, :map, required: true
  attr :allow_lasts, :boolean, default: true
  attr :delete_event, :string, default: "delete_condition"
  attr :can_delete, :boolean, default: nil

  defp condition(assigns) do
    %{form: form, capabilities: capabilities} = assigns
    condition = form.data
    chosen = RuleDraft.chosen(condition.of, capabilities)

    assigns =
      assign(assigns,
        condition: condition,
        id: "condition-#{condition.id}",
        kind: chosen && chosen.kind,
        other: RuleDraft.other(condition, capabilities),
        others: if(chosen, do: other_options(condition.of, chosen, capabilities), else: [])
      )

    ~H"""
    <div id={@id} class="space-y-2 border-l-4 border-base-300 pl-3 text-sm">
      <input type="hidden" name={@form[:id].name} value={@condition.id} />
      <div class="flex items-center gap-2">
        <div class="min-w-0 flex-1">
          <.input
            field={@form[:of]}
            id={"#{@id}-of"}
            type="select"
            class={long_select()}
            prompt={gettext("Choose what to look at")}
            options={condition_options(@capabilities, @line)}
            aria-label={gettext("What to look at")}
            required
          />
        </div>
        <button
          :if={if is_nil(@can_delete), do: length(@line.conditions) > 1, else: @can_delete}
          type="button"
          class="btn btn-sm btn-ghost"
          phx-click={@delete_event}
          phx-value-line={@line.id}
          phx-value-condition={@condition.id}
          aria-label={gettext("Delete condition")}
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
      <div :if={@kind || @condition.of in ["time", "days"]} class="flex flex-wrap items-center gap-2">
        <%= cond do %>
          <% @condition.of == "time" -> %>
            <span>{gettext("is between")}</span>
            <.time_bound
              id={"#{@id}-from"}
              kind_field={@form[:from_kind]}
              time_field={@form[:from]}
              offset_field={@form[:from_offset]}
              current_kind={@condition.from_kind}
              time_label={gettext("From")}
              kind_label={gettext("From kind")}
              offset_label={gettext("From offset in minutes")}
            />
            <span>{gettext("and")}</span>
            <.time_bound
              id={"#{@id}-to"}
              kind_field={@form[:to_kind]}
              time_field={@form[:to]}
              offset_field={@form[:to_offset]}
              current_kind={@condition.to_kind}
              time_label={gettext("To")}
              kind_label={gettext("To kind")}
              offset_label={gettext("To offset in minutes")}
            />
          <% @condition.of == "days" -> %>
            <input type="hidden" name={@form[:days].name <> "[]"} value="" />
            <div class="flex flex-wrap gap-2" role="group" aria-label={gettext("Days of the week")}>
              <label
                :for={{key, label} <- day_options()}
                class="flex cursor-pointer items-center gap-1.5 rounded-field border border-base-300 px-2.5 py-1 text-xs"
              >
                <input
                  type="checkbox"
                  id={"#{@id}-day-#{key}"}
                  name={@form[:days].name <> "[]"}
                  value={key}
                  checked={key in (@condition.days || [])}
                  class="checkbox checkbox-xs"
                />
                <span>{label}</span>
              </label>
            </div>
          <% @kind.type == :number -> %>
            <.input
              field={@form[:compare]}
              id={"#{@id}-compare"}
              type="select"
              class="select w-auto"
              options={[{gettext("is above"), "above"}, {gettext("is below"), "below"}]}
              aria-label={gettext("Above or below")}
            />
            <span :if={@other != ""}>{other_name(@other, @capabilities)} +</span>
            <.value
              id={"#{@id}-than"}
              field={@form[:than]}
              kind={%{@kind | min: nil, max: nil}}
              label={gettext("Value")}
            />
            <%!-- Together, so that on a phone the words stay with their value. --%>
            <div class="flex flex-wrap items-center gap-2">
              <span>
                {if @condition.compare == "below",
                  do: gettext("until above"),
                  else: gettext("until below")}
              </span>
              <span :if={@other != ""}>{other_name(@other, @capabilities)} +</span>
              <.value
                id={"#{@id}-until"}
                field={@form[:until]}
                kind={%{@kind | min: nil, max: nil}}
                label={gettext("Until")}
              />
            </div>
          <% true -> %>
            <span>{gettext("is")}</span>
            <.value
              id={"#{@id}-value"}
              field={@form[:value]}
              kind={@kind}
              label={gettext("Value")}
            />
        <% end %>
      </div>
      <div class="flex flex-wrap items-center justify-between gap-x-4">
        <.now
          :if={@kind || @condition.of in ["time", "days"]}
          of={
            cond do
              @kind -> RuleDraft.of(@condition.of)
              @condition.of == "days" -> "days"
              true -> "time"
            end
          }
          why={@why}
          world={@world}
          capabilities={@capabilities}
        />
        <details
          :if={@kind && (@allow_lasts || @others != [])}
          id={"#{@id}-more"}
          class="open:w-full"
          open={@other != "" or (@allow_lasts and @condition.minutes not in ["", "0"])}
          phx-mounted={JS.ignore_attributes("open")}
        >
          <summary class="cursor-pointer py-1">{gettext("More options")}</summary>
          <div class="space-y-2 pt-1">
            <div :if={@allow_lasts} class="flex flex-wrap items-center gap-2">
              <span>{gettext("for at least")}</span>
              <%!-- Any step, as the browser cannot point at an error in what is closed. --%>
              <.input
                field={@form[:minutes]}
                id={"#{@id}-minutes"}
                type="number"
                class="input w-20"
                step="any"
                placeholder="0"
                aria-label={gettext("For at least, in minutes")}
                phx-debounce="300"
              />
              <span>{gettext("minutes")}</span>
            </div>
            <.input
              :if={@others != []}
              field={@form[:other]}
              id={"#{@id}-other"}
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
  attr :field, Phoenix.HTML.FormField, required: true
  attr :kind, :map, required: true
  attr :label, :string, required: true
  attr :allow_toggle, :boolean, default: false

  defp value(%{kind: %{type: :number}} = assigns) do
    ~H"""
    <span class="flex items-center gap-1">
      <.input
        field={@field}
        id={@id}
        type="number"
        class="input w-20"
        min={Capability.to_input(@kind, @kind.min)}
        max={Capability.to_input(@kind, @kind.max)}
        step="any"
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
      field={@field}
      id={@id}
      type="select"
      class="select w-auto"
      prompt={gettext("Choose")}
      options={value_options(@kind, @allow_toggle)}
      aria-label={@label}
      required
    />
    """
  end

  defp value_options(%{type: :boolean} = kind, true) do
    [
      {gettext("Toggle"), "toggle"}
      | for(value <- [true, false], do: {Capability.words(kind, value), to_string(value)})
    ]
  end

  defp value_options(%{type: :boolean} = kind, _allow_toggle),
    do: for(value <- [true, false], do: {Capability.words(kind, value), to_string(value)})

  defp value_options(%{type: :enum, values: values} = kind, _allow_toggle),
    do: for(value <- values, do: {Capability.words(kind, value), value})

  attr :id, :string, required: true
  attr :kind_field, Phoenix.HTML.FormField, required: true
  attr :time_field, Phoenix.HTML.FormField, required: true
  attr :offset_field, Phoenix.HTML.FormField, required: true
  attr :current_kind, :string, required: true
  attr :time_label, :string, required: true
  attr :kind_label, :string, required: true
  attr :offset_label, :string, required: true

  defp time_bound(assigns) do
    sun_available? =
      Huismus.Clock.location() != nil or assigns.current_kind in ["sunrise", "sunset"]

    options =
      if sun_available?,
        do: [
          {gettext("Time"), "clock"},
          {gettext("Sunrise"), "sunrise"},
          {gettext("Sunset"), "sunset"}
        ],
        else: [{gettext("Time"), "clock"}]

    assigns = assign(assigns, options: options, sun_available?: sun_available?)

    ~H"""
    <span class="flex flex-wrap items-center gap-1.5">
      <.input
        :if={@sun_available?}
        field={@kind_field}
        id={"#{@id}-kind"}
        type="select"
        class="select w-auto"
        options={@options}
        aria-label={@kind_label}
      />
      <input :if={!@sun_available?} type="hidden" name={@kind_field.name} value="clock" />
      <.input
        :if={@current_kind == "clock"}
        field={@time_field}
        id={@id}
        type="time"
        class="input w-32"
        aria-label={@time_label}
        required
      />
      <span :if={@current_kind in ["sunrise", "sunset"]} class="flex items-center gap-1">
        <span>+</span>
        <.input
          field={@offset_field}
          id={"#{@id}-offset"}
          type="number"
          class="input w-20"
          min="-720"
          max="720"
          step="1"
          aria-label={@offset_label}
          phx-debounce="300"
        />
        <span>{gettext("min")}</span>
      </span>
    </span>
    """
  end

  defp day_options do
    [
      {"mon", gettext("Mon")},
      {"tue", gettext("Tue")},
      {"wed", gettext("Wed")},
      {"thu", gettext("Thu")},
      {"fri", gettext("Fri")},
      {"sat", gettext("Sat")},
      {"sun", gettext("Sun")}
    ]
  end

  defp condition_options(capabilities, line) do
    set = Enum.map(line.settings, & &1.of)
    of_devices = Map.reject(capabilities, fn {of, _} -> RuleDraft.option(of) in set end)

    [
      {gettext("The time"), "time"},
      {gettext("Days of the week"), "days"}
      | options(of_devices, fn _capability -> true end)
    ]
  end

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

  defp event_options(capabilities) do
    options =
      for {of, capability} <- capabilities,
          capability.kind.type == :event,
          do: {capability.area, {capability.option, RuleDraft.option(of)}}

    {without, within} =
      options |> Enum.sort() |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> Map.pop(nil, [])

    cond do
      within == %{} -> without
      without == [] -> Enum.sort(within)
      true -> Enum.sort(within) ++ [{gettext("No area"), without}]
    end
  end

  defp event_value_options(%{values: values} = kind) when is_list(values),
    do: for(value <- values, do: {Capability.words(kind, value), value})

  defp event_value_options(_kind), do: []

  # By area. Texts are left out, as nothing says what they can be.
  defp options(capabilities, fits?) do
    options =
      for {of, capability} <- capabilities,
          capability.kind.type not in [:string, :event] and fits?.(capability),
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
