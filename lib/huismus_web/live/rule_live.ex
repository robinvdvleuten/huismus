defmodule HuismusWeb.RuleLive do
  @moduledoc """
  The form to make or change one rule. Below it is what the rule would do
  right now, before it is saved.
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
    socket = assign(socket, id: params["id"], error: nil, page_title: title)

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
      {:error, reason} -> {:noreply, assign(socket, error: error_text(reason))}
    end
  end

  def handle_event("delete", _params, socket) do
    # Nothing to do when it was just deleted on another page.
    with %{id: id} = saved when id != nil <- saved(socket.assigns.id), do: Rules.delete(saved)
    {:noreply, push_navigate(socket, to: ~p"/rules")}
  end

  defp change(socket, fun),
    do: socket |> assign(draft: fun.(socket.assigns.draft), error: nil) |> load()

  defp load(socket) do
    devices = Home.devices()
    capabilities = Capability.index(devices)
    world = Rules.world(devices)

    assign(socket,
      capabilities: capabilities,
      world: world,
      preview: preview(socket.assigns, capabilities, world)
    )
  end

  # What the rules would decide with this one as it is now, next to what they
  # decide already.
  defp preview(assigns, capabilities, world) do
    saved = saved(assigns.id)

    with {:ok, json} <- RuleDraft.to_json(assigns.draft, capabilities),
         :ok <- Rules.check(saved, json) do
      list = Rules.list()
      draft = %{saved | rule: json}

      changed =
        if saved.id,
          do: Enum.map(list, &if(&1.id == saved.id, do: draft, else: &1)),
          else: list ++ [draft]

      memory = Rules.memory()

      %{
        rule_id: saved.id,
        rules: index(changed),
        before: Engine.decide(Rules.running(list), memory, world),
        now: Engine.decide(Rules.running(changed), memory, world)
      }
    else
      {:error, reason} -> %{error: error_text(reason)}
    end
  end

  defp error_text(:incomplete), do: gettext("Fill in the empty fields.")

  defp error_text({:until, number}),
    do: gettext("Line %{number} would end before it starts. Check its “until”.", number: number)

  defp error_text(:no_margin) do
    gettext(
      "A measurement moves all the time. Let “until” differ from the first value, so the device does not keep switching."
    )
  end

  defp error_text(:out_of_range), do: gettext("The device cannot take one of these values.")

  defp error_text({:twice, nil}), do: gettext("The “otherwise” sets the same thing twice.")

  defp error_text({:twice, number}),
    do: gettext("Line %{number} sets the same thing twice.", number: number)

  defp error_text(:circle) do
    gettext("What a line sets would change whether it holds, so it could keep switching.")
  end

  defp error_text({:invalid, "between"}), do: gettext("The two times are the same.")
  defp error_text({:invalid, "lines"}), do: gettext("Add a line.")
  defp error_text(reason), do: gettext("Not possible: %{reason}", reason: inspect(reason))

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
        class="space-y-6 [&_.fieldset]:mb-0"
      >
        <input type="hidden" name="rule[draft]" value={RuleDraft.to_text(@draft)} />
        <p class="text-sm text-base-content/70">
          {gettext("Each device follows the first line that holds and sets it.")}
        </p>
        <fieldset
          :for={{line, index} <- Enum.with_index(@draft["lines"])}
          id={"line-#{line["id"]}"}
          class="space-y-2 rounded-box border border-base-300 p-4"
        >
          <legend class="px-1 text-sm font-semibold">
            {gettext("Line %{number}", number: index + 1)}
          </legend>
          <.setting
            :for={setting <- line["settings"]}
            setting={setting}
            name={"rule[lines][#{line["id"]}][settings]"}
            line={line["id"]}
            only={length(line["settings"]) == 1}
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
          <div class="text-sm">
            <span :if={length(line["conditions"]) < 2}>{gettext("while")}</span>
            <.input
              :if={length(line["conditions"]) > 1}
              id={"line-#{line["id"]}-match"}
              name={"rule[lines][#{line["id"]}][match]"}
              type="select"
              class="select w-auto"
              options={[
                {gettext("while all of these hold"), "all"},
                {gettext("while one of these holds"), "any"}
              ]}
              value={line["match"]}
              aria-label={gettext("How many must hold")}
            />
          </div>
          <.condition
            :for={condition <- line["conditions"]}
            line={line}
            condition={condition}
            capabilities={@capabilities}
          />
          <div class="flex flex-wrap gap-2">
            <button
              type="button"
              class="btn btn-sm"
              phx-click="add_condition"
              phx-value-line={line["id"]}
            >
              {gettext("Add condition")}
            </button>
            <button
              :if={index > 0}
              type="button"
              class="btn btn-sm"
              phx-click="raise_line"
              phx-value-line={line["id"]}
            >
              {gettext("Move up")}
            </button>
            <button
              :if={length(@draft["lines"]) > 1}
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
            capabilities={@capabilities}
          />
          <button type="button" class="btn btn-sm" phx-click="add_setting">
            {gettext("Add device")}
          </button>
        </fieldset>
        <section
          id="rule-preview"
          aria-live="polite"
          class="space-y-3 rounded-box bg-base-200 p-4 text-sm"
        >
          <h2 class="font-semibold">{gettext("Right now")}</h2>
          <p :if={@preview[:error]} class="text-base-content/70">{@preview.error}</p>
          <%= if @preview[:rules] do %>
            <p :for={text <- preview_texts(@preview, @capabilities)}>{text}</p>
            <.rule_lines
              id="rule-preview-lines"
              rule_id={@preview.rule_id}
              rules={@preview.rules}
              memory={@preview.now}
              world={@world}
              capabilities={@capabilities}
            />
          <% end %>
        </section>
        <p :if={@error} id="rule-error" role="alert" class="text-sm text-error">{@error}</p>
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
      </form>
    </Layouts.app>
    """
  end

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
    <div id={@id} class="flex flex-wrap items-center gap-2 text-sm">
      <span>{gettext("Set")}</span>
      <.input
        id={"#{@id}-of"}
        name={"#{@name}[of]"}
        type="select"
        class="select w-auto max-w-full"
        prompt={gettext("Choose a device")}
        options={options(@capabilities, & &1.kind.settable)}
        value={@setting["of"]}
        aria-label={gettext("What to set")}
        required
      />
      <%!-- Together, so that on a phone the cross stays with what it deletes. --%>
      <div class="flex items-center gap-2">
        <span :if={@kind}>{gettext("to")}</span>
        <.value
          :if={@kind}
          id={"#{@id}-value"}
          name={"#{@name}[value]"}
          value={@setting["value"]}
          kind={@kind}
          label={gettext("Set to")}
        />
        <button
          :if={!@only}
          type="button"
          class="btn btn-sm btn-ghost"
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
  attr :capabilities, :map, required: true

  defp condition(assigns) do
    %{line: line, condition: condition, capabilities: capabilities} = assigns
    chosen = RuleDraft.chosen(condition["of"], capabilities)

    assigns =
      assign(assigns,
        id: "condition-#{condition["id"]}",
        name: "rule[lines][#{line["id"]}][conditions][#{condition["id"]}]",
        kind: chosen && chosen.kind,
        others: if(chosen, do: other_options(condition["of"], chosen, capabilities), else: [])
      )

    ~H"""
    <div id={@id} class="flex flex-wrap items-center gap-2 border-l-4 border-base-300 pl-3 text-sm">
      <.input
        id={"#{@id}-of"}
        name={"#{@name}[of]"}
        type="select"
        class="select w-auto max-w-full"
        prompt={gettext("Choose what to look at")}
        options={condition_options(@capabilities, @line)}
        value={@condition["of"]}
        aria-label={gettext("What to look at")}
        required
      />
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
        <% @kind && @kind.type == :number -> %>
          <.input
            id={"#{@id}-compare"}
            name={"#{@name}[compare]"}
            type="select"
            class="select w-auto"
            options={[{gettext("is above"), "above"}, {gettext("is below"), "below"}]}
            value={@condition["compare"]}
            aria-label={gettext("Above or below")}
          />
          <.input
            :if={@others != []}
            id={"#{@id}-other"}
            name={"#{@name}[other]"}
            type="select"
            class="select w-auto max-w-full"
            prompt={gettext("a fixed value")}
            options={@others}
            value={@condition["other"]}
            aria-label={gettext("Compare with")}
          />
          <span :if={@condition["other"] != ""} aria-hidden="true">+</span>
          <.value
            id={"#{@id}-than"}
            name={"#{@name}[than]"}
            value={@condition["than"]}
            kind={%{@kind | min: nil, max: nil}}
            label={gettext("Value")}
          />
          <span>
            {if @condition["compare"] == "below",
              do: gettext("until above"),
              else: gettext("until below")}
          </span>
          <span :if={@condition["other"] != ""} aria-hidden="true">+</span>
          <.value
            id={"#{@id}-until"}
            name={"#{@name}[until]"}
            value={@condition["until"]}
            kind={%{@kind | min: nil, max: nil}}
            label={gettext("Until")}
          />
        <% @kind -> %>
          <span>{gettext("is")}</span>
          <.value
            id={"#{@id}-value"}
            name={"#{@name}[value]"}
            value={@condition["value"]}
            kind={@kind}
            label={gettext("Value")}
          />
        <% true -> %>
      <% end %>
      <%= if @kind do %>
        <span>{gettext("for at least")}</span>
        <.input
          id={"#{@id}-minutes"}
          name={"#{@name}[minutes]"}
          type="number"
          class="input w-20"
          min="0"
          step="1"
          placeholder="0"
          value={@condition["minutes"]}
          aria-label={gettext("For at least, in minutes")}
        />
        <span>{gettext("minutes")}</span>
      <% end %>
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

  defp value_options(%{type: :boolean}), do: [{gettext("yes"), "true"}, {gettext("no"), "false"}]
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
    |> options(&(&1.kind.type == :number and &1.kind.unit == kind.unit))
  end

  # Texts are left out, as nothing says what they can be.
  defp options(capabilities, fits?) do
    options =
      for {of, capability} <- capabilities,
          capability.kind.type != :string and fits?.(capability),
          do: {Capability.full_name(capability), RuleDraft.option(of)}

    Enum.sort(options)
  end
end
