defmodule HuismusWeb.RulesLiveTest do
  # Huismus.Home is one process for the whole app.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Huismus.{Home, Repo, Rules}
  alias Huismus.Rules.Runner

  @entry "rules-page-test"

  setup do
    on_exit(fn -> Home.remove_entry(@entry) end)

    for {uid, capabilities} <- [
          {"Fan", [%{key: "fan_speed", kind: "fan_speed"}]},
          {"Bathroom", [%{key: "humidity", kind: "humidity"}, %{key: "smoke", kind: "smoke"}]}
        ] do
      Home.announce(@entry, %{uid: uid, name: uid, capabilities: capabilities})
      Home.available(@entry, uid, true)
    end

    report("Fan", %{"fan_speed" => 0.2})
    report("Bathroom", %{"humidity" => 0.5, "smoke" => false})
    %{fan: id("Fan"), bathroom: id("Bathroom")}
  end

  defp report(uid, values), do: Home.report(@entry, uid, values)
  defp id(uid), do: Enum.find(Home.devices(), &(&1.entry == @entry and &1.uid == uid)).id

  defp create(context) do
    humid = %{"of" => [context.bathroom, "humidity"], "than" => 0.7, "margin" => 0.1}

    {:ok, saved} =
      Rules.create(%{
        "version" => 1,
        "kind" => "while",
        "target" => %{"device" => context.fan, "keys" => ["fan_speed"]},
        "lines" => [%{"id" => "a", "if" => %{"above" => humid}, "set" => %{"fan_speed" => 0.8}}],
        "otherwise" => %{"fan_speed" => 0.2}
      })

    saved
  end

  # Until the runner, which gets the same events, did its part.
  defp await(view, selector, text, tries \\ 50) do
    if not has_element?(view, selector, text) and tries > 0 do
      Process.sleep(20)
      await(view, selector, text, tries - 1)
    else
      assert has_element?(view, selector, text)
    end
  end

  test "shows which line holds and why, and what the rule did", context do
    %{id: id} = create(context)
    start_supervised!({Runner, []})
    {:ok, view, _html} = live(context.conn, ~p"/rules")

    await(view, "#rule-#{id}-status", "Set to 20 %")
    assert has_element?(view, "#rule-#{id}-lines-otherwise .badge", "Now")

    line = "#rule-#{id}-lines-a"
    assert has_element?(view, line, "Bathroom · Humidity is above 70 %, until below 60 %")
    assert has_element?(view, line, "now 50.0 %")
    assert has_element?(view, line, "Does not hold")

    report("Bathroom", %{"humidity" => 0.72})
    await(view, "#{line} .badge", "Now")
    # Nothing answers for this fan, so it says itself what it is set to.
    report("Fan", %{"fan_speed" => 0.8})
    await(view, "#rule-#{id}-status", "Set to 80 %")
    assert has_element?(view, "#rule-#{id}-decisions", "Bathroom · Humidity 72.0 %")

    Home.available(@entry, "Bathroom", false)
    await(view, line, "A value is unknown, so this line keeps holding")
  end

  test "offers to set a device again that was changed by hand", context do
    %{id: id} = create(context)
    start_supervised!({Runner, []})
    {:ok, view, _html} = live(context.conn, ~p"/rules")
    await(view, "#rule-#{id}-status", "Set to 20 %")
    refute has_element?(view, "button", "Set again")

    report("Fan", %{"fan_speed" => 0.5})
    await(view, "#rule-#{id}-status", "Changed to 50 %")
    view |> element("button", "Set again") |> render_click()
    await(view, "#rule-#{id}-status", "Setting 20 %")
  end

  test "still shows a rule when its devices are gone", context do
    %{id: id} = create(context)
    start_supervised!({Runner, []})
    {:ok, view, _html} = live(context.conn, ~p"/rules")
    await(view, "#rule-#{id}-status", "Set to 20 %")

    Home.remove_entry(@entry)
    await(view, "#rule-#{id}-lines-a", "a device that is gone is above 0.7")
    assert has_element?(view, "#rule-#{id}-status", "the device cannot be reached now")

    {:ok, form, _html} = live(context.conn, ~p"/rules/#{id}")
    refute has_element?(form, "#rule-target option[selected][value*='/']")
  end

  test "turns a rule off and deletes it", context do
    %{id: id} = create(context)
    {:ok, view, _html} = live(context.conn, ~p"/rules")

    view |> element("#rule-#{id}-toggle") |> render_click()
    await(view, "#rule-#{id}-status", "Off")
    assert [%{enabled: false}] = Rules.list()

    view |> element("button", "Delete") |> render_click()
    assert render(view) =~ "No rules yet."
    assert Rules.list() == []
  end

  test "shows a rule of a later version, only to delete it", %{conn: conn} do
    %{id: id} = Repo.insert!(%Rules.SavedRule{rule: %{"version" => 2, "kind" => "when"}})
    {:ok, view, _html} = live(conn, ~p"/rules")

    assert has_element?(view, "#rule-#{id}", "A rule this version cannot read")
    refute has_element?(view, "#rule-#{id} a", "Change")
    assert {:error, {:live_redirect, %{to: "/rules"}}} = live(conn, ~p"/rules/#{id}")
  end

  test "makes a rule, and shows what it would do first", context do
    {:ok, view, _html} = live(context.conn, ~p"/rules/new")
    form = fn params -> view |> form("#rule-form", rule: params) |> render_change() end
    humidity = "#{context.bathroom}/humidity"

    form.(%{"target" => "#{context.fan}/fan_speed"})
    assert has_element?(view, "#rule-preview", "Fill in the empty fields.")

    [line, condition] = ids(view)
    set = &%{"lines" => %{line => Map.merge(%{"conditions" => %{condition => &2}}, &1)}}
    form.(set.(%{"value" => "80"}, %{"of" => humidity}))
    form.(set.(%{}, %{"than" => "70", "until" => "70"}))
    assert has_element?(view, "#rule-preview", "A measurement moves all the time.")

    form.(set.(%{}, %{"until" => "60"}))
    assert has_element?(view, "#rule-preview", "Saving leaves the device as it is.")
    report("Bathroom", %{"humidity" => 0.8})
    assert has_element?(view, "#rule-preview", "Saving sets Fan · Fan speed to 80 %.")
    assert Rules.list() == []

    view |> form("#rule-form") |> render_submit()
    assert_redirect(view, ~p"/rules")

    assert [%{rule: %{"lines" => [%{"id" => ^line, "set" => %{"fan_speed" => 0.8}}]}}] =
             Rules.list()
  end

  defp ids(view) do
    [_, line, condition] =
      Regex.run(~r/lines\]\[(\w+)\]\[conditions\]\[(\w+)\]/, render(view))

    [line, condition]
  end

  test "changes a rule, with a line and a condition more", context do
    saved = create(context)
    {:ok, view, _html} = live(context.conn, ~p"/rules/#{saved.id}")
    assert has_element?(view, "#line-a-value[value='80']")

    view |> element("#line-a button", "Add condition") |> render_click()
    assert has_element?(view, "#rule-preview", "Fill in the empty fields.")

    [_, second] =
      Regex.scan(~r/phx-value-condition="(\w+)"/, render(view), capture: :all_but_first)

    view |> element("#condition-#{second} button") |> render_click()

    view |> element("button", "Add line") |> render_click()
    [added] = Regex.run(~r/line-(\w{10})-value/, render(view), capture: :all_but_first)
    view |> element("#line-#{added} button", "Move up") |> render_click()
    [_, condition] = Regex.run(~r/\[#{added}\]\[conditions\]\[(\w+)\]/, render(view))

    change = fn condition_params ->
      params = %{"value" => "100", "conditions" => %{condition => condition_params}}
      view |> form("#rule-form", rule: %{"lines" => %{added => params}}) |> render_change()
    end

    change.(%{"of" => "#{context.bathroom}/smoke"})
    change.(%{"value" => "true"})
    view |> form("#rule-form") |> render_submit()

    assert [%{rule: %{"lines" => [%{"id" => ^added, "if" => %{"is" => _}}, %{"id" => "a"}]}}] =
             Rules.list()
  end

  test "says why a rule cannot be saved", context do
    saved = create(context)
    {:ok, view, _html} = live(context.conn, ~p"/rules/new")
    view |> form("#rule-form", rule: %{"target" => "#{context.fan}/fan_speed"}) |> render_change()
    [line, condition] = ids(view)

    set = &%{"lines" => %{line => %{"value" => "80", "conditions" => %{condition => &1}}}}
    view |> form("#rule-form", rule: set.(%{"of" => "time"})) |> render_change()

    view
    |> form("#rule-form", rule: set.(%{"from" => "23:00", "to" => "07:00"}))
    |> render_submit()

    assert has_element?(view, "#rule-error", "Another rule sets this already.")
    assert [%{id: id}] = Rules.list()
    assert id == saved.id
  end
end
