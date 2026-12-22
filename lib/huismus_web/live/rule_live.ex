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
    socket = assign(socket, id: params["id"], error: nil)

    case draft(params["id"]) do
      {:ok, draft} ->
        {:ok, socket |> assign(draft: draft) |> load()}

      {:error, message} ->
        {:ok, socket |> put_flash(:error, message) |> push_navigate(to: ~p"/rules")}
    end
  end

  defp draft(nil), do: {:ok, RuleDraft.new()}

  defp draft(id) do
    with %{rule: json} <- saved(id) || {:error, gettext("That rule is gone.")},
         {:ok, rule} <- Rule.parse(json),
         {:ok, draft} <- RuleDraft.from_rule(rule, Capability.index(Home.devices())) do
      {:ok, draft}
    else
      {:error, message} when is_binary(message) -> {:error, message}
      _ -> {:error, gettext("That rule cannot be changed on this page.")}
    end
  end

  defp saved(id), do: Enum.find(Rules.list(), &(to_string(&1.id) == id))

  @impl true
  def handle_info(_home_event, socket), do: {:noreply, load(socket)}

  @impl true
  def handle_event("change", %{"rule" => params}, socket),
    do: {:noreply, change(socket, &RuleDraft.merge(&1, params))}

  def handle_event("add_line", _params, socket),
    do: {:noreply, change(socket, &RuleDraft.add_line/1)}

  def handle_event("delete_line", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_line(&1, line))}

  def handle_event("raise_line", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.raise_line(&1, line))}

  def handle_event("add_condition", %{"line" => line}, socket),
    do: {:noreply, change(socket, &RuleDraft.add_condition(&1, line))}

  def handle_event("delete_condition", %{"line" => line, "condition" => condition}, socket),
    do: {:noreply, change(socket, &RuleDraft.delete_condition(&1, line, condition))}

  def handle_event("save", %{"rule" => params}, socket) do
    socket = change(socket, &RuleDraft.merge(&1, params))

    # One that was deleted meanwhile is saved as a new one.
    saved = saved(socket.assigns.id) || %SavedRule{}

    with {:ok, json} <- RuleDraft.to_json(socket.assigns.draft, socket.assigns.capabilities),
         {:ok, _saved} <- save(saved, json) do
      {:noreply, push_navigate(socket, to: ~p"/rules")}
    else
      {:error, reason} -> {:noreply, assign(socket, error: error_text(reason))}
    end
  end

  defp save(%{id: nil}, json), do: Rules.create(json)
  defp save(saved, json), do: Rules.update(saved, json)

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

  defp preview(assigns, capabilities, world) do
    saved = saved(assigns.id) || %SavedRule{}

    with {:ok, json} <- RuleDraft.to_json(assigns.draft, capabilities),
         {:ok, rule} <- Rules.check(saved, json) do
      before = Rules.memory(saved)

      %{
        rule: rule,
        before: before.wanted,
        now: Engine.decide(rule, before, world),
        on: saved.enabled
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

  defp error_text(:target_taken),
    do: gettext("Another rule sets this already. Add a line to that rule.")

  defp error_text(:circle) do
    gettext("This rule and another one would keep reacting to each other.")
  end

  defp error_text(:reads_its_target),
    do: gettext("A rule cannot depend on what it sets itself.")

  defp error_text({:invalid, "between"}), do: gettext("The two times are the same.")
  defp error_text({:invalid, "lines"}), do: gettext("Add a line.")
  defp error_text(reason), do: gettext("Not possible: %{reason}", reason: inspect(reason))

  @impl true
  def render(assigns) do
    assigns =
      assign(assigns, target: RuleDraft.chosen(assigns.draft["target"], assigns.capabilities))

    ~H"""
    <Layouts.app flash={@flash}>
      <.header>{if @id, do: gettext("Change rule"), else: gettext("New rule")}</.header>
      <form
        id="rule-form"
        phx-change="change"
        phx-submit="save"
        class="space-y-6 [&_.fieldset]:mb-0"
      >
        <.input
          id="rule-target"
          name="rule[target]"
          type="select"
          label={gettext("What to set")}
          prompt={gettext("Choose a device")}
          options={target_options(@capabilities)}
          value={@draft["target"]}
          required
        />
        <%= if @target do %>
          <p class="text-sm text-base-content/70">
            {gettext("Huismus uses the first line that holds, from top to bottom.")}
          </p>
          <fieldset
            :for={{line, index} <- Enum.with_index(@draft["lines"])}
            id={"line-#{line["id"]}"}
            class="space-y-2 rounded-box border border-base-300 p-4"
          >
            <legend class="px-1 text-sm font-semibold">
              {gettext("Line %{number}", number: index + 1)}
            </legend>
            <div class="flex flex-wrap items-center gap-2 text-sm">
              <span>{gettext("Set to")}</span>
              <.value
                id={"line-#{line["id"]}-value"}
                name={"rule[lines][#{line["id"]}][value]"}
                value={line["value"]}
                kind={@target.kind}
                label={gettext("Set to")}
              />
              <span :if={length(line["conditions"]) < 2}>{gettext("while")}</span>
              <span :if={length(line["conditions"]) > 1}>
                <.input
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
              </span>
            </div>
            <.condition
              :for={condition <- line["conditions"]}
              line={line}
              condition={condition}
              capabilities={@capabilities}
              target={@draft["target"]}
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
          <div class="flex flex-wrap items-center gap-2 text-sm">
            <span>{gettext("Otherwise")}</span>
            <.input
              id="rule-otherwise"
              name="rule[otherwise]"
              type="select"
              class="select w-auto"
              options={[{gettext("leave it as it is"), "leave"}, {gettext("set to"), "set"}]}
              value={@draft["otherwise"]}
              aria-label={gettext("Otherwise")}
            />
            <.value
              :if={@draft["otherwise"] == "set"}
              id="rule-otherwise-value"
              name="rule[otherwise_value]"
              value={@draft["otherwise_value"]}
              kind={@target.kind}
              label={gettext("Otherwise set to")}
            />
          </div>
          <section
            id="rule-preview"
            aria-live="polite"
            class="space-y-3 rounded-box bg-base-200 p-4 text-sm"
          >
            <h2 class="font-semibold">{gettext("Right now")}</h2>
            <p :if={@preview[:error]} class="text-base-content/70">{@preview.error}</p>
            <%= if @preview[:rule] do %>
              <p>{preview_text(@preview, @capabilities)}</p>
              <.rule_lines
                id="rule-preview-lines"
                rule={@preview.rule}
                memory={@preview.now}
                world={@world}
                capabilities={@capabilities}
              />
            <% end %>
          </section>
        <% end %>
        <p :if={@error} id="rule-error" role="alert" class="text-sm text-error">{@error}</p>
        <div class="flex gap-2">
          <.button variant="primary" phx-disable-with={gettext("Saving")}>{gettext("Save")}</.button>
          <.button navigate={~p"/rules"} class="btn btn-ghost">{gettext("Cancel")}</.button>
        </div>
      </form>
    </Layouts.app>
    """
  end

  defp preview_text(%{on: false}, _capabilities), do: gettext("This rule is off.")

  defp preview_text(%{rule: rule, before: before, now: %{wanted: wanted}}, capabilities) do
    cond do
      wanted.set == nil ->
        gettext("Saving leaves the device as it is.")

      before != nil and {before.line, before.set} == {wanted.line, wanted.set} ->
        gettext("Saving changes nothing now.")

      true ->
        gettext("Saving sets %{what} to %{value}.",
          what: target_text(rule, capabilities),
          value: set_text(rule, wanted.set, capabilities)
        )
    end
  end

  attr :line, :map, required: true
  attr :condition, :map, required: true
  attr :capabilities, :map, required: true
  attr :target, :string, required: true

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
        options={condition_options(@capabilities, @target)}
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

  defp target_options(capabilities), do: options(capabilities, & &1.kind.settable)

  defp condition_options(capabilities, target) do
    of_devices = capabilities |> Map.reject(fn {of, _} -> RuleDraft.option(of) == target end)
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
          do: {"#{capability.device} · #{capability.name}", RuleDraft.option(of)}

    Enum.sort(options)
  end
end
