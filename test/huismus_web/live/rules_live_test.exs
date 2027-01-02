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
          {"Curtain", [%{key: "position", kind: "position"}]},
          {"Bathroom", [%{key: "humidity", kind: "humidity"}, %{key: "smoke", kind: "smoke"}]}
        ] do
      Home.announce(@entry, %{uid: uid, name: uid, capabilities: capabilities})
      Home.available(@entry, uid, true)
    end

    report("Fan", %{"fan_speed" => 0.2})
    report("Curtain", %{"position" => 0.5})
    report("Bathroom", %{"humidity" => 0.5, "smoke" => false})
    %{fan: id("Fan"), curtain: id("Curtain"), bathroom: id("Bathroom")}
  end

  defp report(uid, values), do: Home.report(@entry, uid, values)
  defp id(uid), do: Enum.find(Home.devices(), &(&1.entry == @entry and &1.uid == uid)).id

  defp create(context) do
    humid = %{"of" => [context.bathroom, "humidity"], "than" => 0.7, "margin" => 0.1}

    line = %{"id" => "a", "if" => %{"above" => humid}, "set" => fan(context, 0.8)}
    create([line], %{"otherwise" => fan(context, 0.2)})
  end

  defp create(lines, otherwise) do
    json = %{"version" => 1, "kind" => "while", "lines" => lines}
    {:ok, saved} = Rules.save(Map.merge(json, otherwise))
    saved
  end

  defp create_smoke(context) do
    smoke = %{"is" => %{"of" => [context.bathroom, "smoke"], "value" => true}}
    set = Map.put(fan(context, 0), context.curtain, %{"position" => 1})
    create([%{"id" => "s", "if" => smoke, "set" => set}], %{})
  end

  defp fan(context, speed), do: %{context.fan => %{"fan_speed" => speed}}

  # Until the runner, which gets the same events, did its part.
  defp await(view, selector, text) do
    Rules.subscribe()
    do_await(view, selector, text)
  end

  defp do_await(view, selector, text) do
    _ = :sys.get_state(view.pid)

    if has_element?(view, selector, text) do
      :ok
    else
      receive do
        event when event in [:rules_ran, :rules_changed] -> do_await(view, selector, text)
      after
        2_000 -> assert has_element?(view, selector, text)
      end
    end
  end

  # No status: the device has what the rule wants.
  defp await_set(view, id) do
    Rules.subscribe()
    do_await_set(view, id)
  end

  defp do_await_set(view, id) do
    _ = :sys.get_state(view.pid)

    if not has_element?(view, "#rule-#{id}-status") do
      :ok
    else
      receive do
        event when event in [:rules_ran, :rules_changed] -> do_await_set(view, id)
      after
        2_000 -> refute has_element?(view, "#rule-#{id}-status")
      end
    end
  end

  test "shows which line holds and why, and what the rule did", context do
    %{id: id} = create(context)
    start_supervised!({Runner, []})
    {:ok, view, _html} = live(context.conn, ~p"/rules")

    await_set(view, id)
    assert has_element?(view, "#rule-#{id}-lines-otherwise .badge", "Decides")

    line = "#rule-#{id}-lines-a"
    assert has_element?(view, line, "Bathroom · Humidity is above 70 %, until below 60 %")
    assert has_element?(view, line, "now: 50.0 %")
    assert has_element?(view, line, "Does not hold")

    report("Bathroom", %{"humidity" => 0.72})
    await(view, "#{line} .badge", "Decides")
    await(view, "#rule-#{id}-status", "Setting: Fan speed 80 %")
    # Nothing answers for this fan, so it says itself what it is set to.
    report("Fan", %{"fan_speed" => 0.8})
    await_set(view, id)
    assert has_element?(view, "#rule-#{id}-decisions", "Bathroom · Humidity 72.0 %")

    Home.available(@entry, "Bathroom", false)
    await(view, line, "A value is unknown, so this line keeps holding")
  end

  test "offers to set a device again that was changed by hand", context do
    %{id: id} = create(context)
    start_supervised!({Runner, []})
    {:ok, view, _html} = live(context.conn, ~p"/rules")
    await_set(view, id)

    report("Fan", %{"fan_speed" => 0.5})
    await(view, "#rule-#{id}-status", "Now: Fan speed 50 %, changed by hand or another app.")
    view |> element("button", "Set again") |> render_click()
    await(view, "#rule-#{id}-status", "Setting: Fan speed 20 %")

    report("Fan", %{"fan_speed" => 0.2})
    await_set(view, id)
    # As after a restart, when the device has not said yet what it has.
    report("Fan", %{"fan_speed" => nil})
    await(view, "#rule-#{id}-status", "The device has not said since what it has.")

    report("Fan", %{"fan_speed" => 0.5})
    # Its integration no longer has it, so there is nothing to set.
    Home.synced(@entry, ["Curtain", "Bathroom"])
    await(view, "#rule-#{id}-status", "Cannot be reached.")
    refute has_element?(view, "button", "Set again")
  end

  test "says that an alarm stays on when it cannot be reached", context do
    %{id: id} = create_smoke(context)
    start_supervised!({Runner, []})
    {:ok, view, _html} = live(context.conn, ~p"/rules")
    line = "#rule-#{id}-lines-s"
    assert has_element?(view, line, ~r/Bathroom: Smoke\s+\(now: No smoke\)/)
    report("Bathroom", %{"smoke" => true})
    await(view, "#rule-#{id}-status", "Curtain: Setting: Open")
    refute has_element?(view, line, "is not known now")

    Home.available(@entry, "Bathroom", false)
    await(view, line, "Bathroom · Smoke is not known now. It stays on")
    assert has_element?(view, line, "Holds:")
    assert has_element?(view, line, "now: Smoke")

    # Off is how to end it when the alarm is broken.
    view |> element("#rule-#{id}-toggle") |> render_click()
    await(view, line, "now: unknown")
    view |> element("#rule-#{id}-toggle") |> render_click()
    await_set(view, id)
    refute has_element?(view, "#{line} .badge")
  end

  test "says which line comes first, and moves a rule up", context do
    %{id: low} = create(context)
    %{id: smoke} = create_smoke(context)
    start_supervised!({Runner, []})
    {:ok, view, _html} = live(context.conn, ~p"/rules")
    await_set(view, smoke)
    refute has_element?(view, "#rule-#{low} button", "Move up")

    report("Bathroom", %{"smoke" => true, "humidity" => 0.8})
    await(view, "#rule-#{smoke}-status", "Curtain: Setting: Open")
    # The smoke holds, but only decides on the curtain.
    refute has_element?(view, "#rule-#{smoke}-status", "Fan")
    setting = "#rule-#{smoke}-lines-s li"
    assert has_element?(view, "#{setting}:has(.badge)", "Curtain")
    refute has_element?(view, "#{setting}:has(.badge)", "Fan")
    assert has_element?(view, setting, "but rule 1, line 1 comes first")

    view |> element("#rule-#{smoke} button", "Move up") |> render_click()
    await(view, "#rule-#{smoke}-status", "Fan: Setting: Fan speed 0 %")
    assert has_element?(view, "#rule-#{low} h2", "2. Fan")
    assert has_element?(view, "#rule-#{smoke} h2", "1. Curtain and 1 more")
    await(view, "#rule-#{low}-decisions", "Fan: Fan speed 0 % · rule 1, line 1 · not finished")

    view |> element("#rule-#{smoke}-toggle") |> render_click()
    await(view, "#rule-#{low}-status", "Setting: Fan speed 80 %")
  end

  test "says which line never has its turn", context do
    create(context)
    %{id: id} = create(context)
    {:ok, view, _html} = live(context.conn, ~p"/rules")
    line = "Never has its turn: rule 1, line 1 comes first at the same times."
    assert has_element?(view, "#rule-#{id}-lines-a", line)

    assert has_element?(
             view,
             "#rule-#{id}-lines-otherwise",
             "Never has its turn: rule 1, otherwise"
           )

    [%{id: first} | _] = Rules.list()
    refute has_element?(view, "#rule-#{first}", "Never has its turn")
  end

  test "still shows a rule when its devices are gone", context do
    %{id: id} = create(context)
    start_supervised!({Runner, []})
    {:ok, view, _html} = live(context.conn, ~p"/rules")
    await_set(view, id)

    Home.remove_entry(@entry)
    await(view, "#rule-#{id}-lines-a", "a device that is gone is above 0.7")
    assert has_element?(view, "#rule-#{id}-status", "Cannot be reached.")

    {:ok, form, _html} = live(context.conn, ~p"/rules/#{id}")
    refute has_element?(form, "#rule-form option[selected][value*='/']")
  end

  test "turns a rule off and deletes it", context do
    %{id: id} = create(context)
    {:ok, view, _html} = live(context.conn, ~p"/rules")

    view |> element("#rule-#{id}-toggle") |> render_click()
    await(view, "#rule-#{id}-off", "Off")
    assert [%{enabled: false}] = Rules.list()

    {:ok, form, _html} = live(context.conn, ~p"/rules/#{id}")
    form |> element("#delete-rule") |> render_click()
    assert_redirect(form, ~p"/rules")
    assert render(view) =~ "No rules yet."
    assert Rules.list() == []
  end

  test "shows a rule of a later version, only to delete it", %{conn: conn} do
    %{id: id} =
      Repo.insert!(%Rules.SavedRule{rule: %{"version" => 2, "kind" => "when"}, position: 1})

    {:ok, view, _html} = live(conn, ~p"/rules")

    assert has_element?(view, "#rule-#{id}", "A rule this version cannot read")
    refute has_element?(view, "#rule-#{id} a")
    assert {:error, {:live_redirect, %{to: "/rules"}}} = live(conn, ~p"/rules/#{id}")
    view |> element("#rule-#{id} button", "Delete") |> render_click()
    assert Rules.list() == []
  end

  test "makes a rule, and shows what it would do first", context do
    {:ok, view, _html} = live(context.conn, ~p"/rules/new")
    form = fn params -> view |> form("#rule-form", rule: params) |> render_change() end
    humidity = "#{context.bathroom}/humidity"

    assert has_element?(view, "#rule-preview", "Fill in the empty fields.")

    [line] = line_ids(view)
    put = &form.(%{"lines" => %{"0" => &1}})
    condition = &put.(%{"conditions" => %{"0" => &1}})
    setting = &put.(%{"settings" => %{&1 => &2}})

    setting.("0", %{"of" => "#{context.fan}/fan_speed"})
    setting.("0", %{"value" => "80"})
    # The line cannot look at what it sets.
    refute has_element?(view, "#line-#{line} [id^=condition] option", "Fan speed")
    condition.(%{"of" => humidity})
    condition.(%{"than" => "70", "until" => "70"})
    assert has_element?(view, "#rule-preview", "A measurement moves all the time.")
    condition.(%{"until" => "60"})
    assert has_element?(view, "#rule-preview", "Saving changes nothing now.")

    view |> element("#line-#{line} button", "Add device") |> render_click()
    setting.("1", %{"of" => "#{context.fan}/fan_speed"})
    setting.("1", %{"value" => "10"})
    assert has_element?(view, "#rule-preview", "Line 1: The same thing is set twice.")
    setting.("1", %{"of" => "#{context.curtain}/position"})

    view |> element("#otherwise button", "Add device") |> render_click()
    form.(%{"otherwise" => %{"0" => %{"value" => "20"}}})

    assert has_element?(view, "#rule-preview", "Saving sets Fan: Fan speed 20 %.")
    report("Bathroom", %{"humidity" => 0.8})
    assert has_element?(view, "#rule-preview", "Saving sets Fan: Fan speed 80 %.")
    assert has_element?(view, "#rule-preview", "Saving sets Curtain: 10 % open.")
    assert Rules.list() == []

    view |> form("#rule-form") |> render_submit()

    assert [%{id: id, rule: %{"lines" => [%{"id" => ^line, "set" => set}]} = rule}] = Rules.list()
    assert_redirect(view, ~p"/rules#rule-#{id}")

    assert set == Map.put(fan(context, 0.8), context.curtain, %{"position" => 0.1})
    assert rule["otherwise"] == fan(context, 0.2)
  end

  defp line_ids(view) do
    ~r/id="line-(\w+)"/ |> Regex.scan(render(view), capture: :all_but_first) |> List.flatten()
  end

  # The ids of the settings in a line, or in the otherwise.
  defp settings(view, part) do
    selector = if part == "otherwise", do: "#otherwise", else: "#line-#{part}"
    html = view |> element(selector) |> render()
    ~r/id="setting-(\w+)"/ |> Regex.scan(html, capture: :all_but_first) |> List.flatten()
  end

  test "changes a rule, with a line and a condition more", context do
    saved = create(context)
    {:ok, view, _html} = live(context.conn, ~p"/rules/#{saved.id}")
    assert has_element?(view, "#line-a [id^=setting] input[value='80']")

    view |> element("#line-a button", "Add condition") |> render_click()
    assert has_element?(view, "#rule-preview", "Fill in the empty fields.")

    [_, second] =
      Regex.scan(~r/phx-value-condition="(\w+)"/, render(view), capture: :all_but_first)

    view |> element("#condition-#{second} button") |> render_click()

    view |> element("button", "Add line") |> render_click()
    [added] = line_ids(view) -- ["a"]
    # For the same devices as the line above it.
    view |> element("#line-#{added} button", "Move up") |> render_click()

    change = fn condition_params ->
      params = %{
        "settings" => %{"0" => %{"value" => "100"}},
        "conditions" => %{"0" => condition_params}
      }

      view |> form("#rule-form", rule: %{"lines" => %{"0" => params}}) |> render_change()
    end

    change.(%{"of" => "#{context.bathroom}/smoke"})
    change.(%{"value" => "true"})
    view |> form("#rule-form") |> render_submit()

    assert [%{rule: %{"lines" => [%{"id" => ^added, "if" => %{"is" => _}}, %{"id" => "a"}]}}] =
             Rules.list()
  end

  test "says at each part of the form what it does now", context do
    %{id: low} = create(context)
    %{id: id} = create_smoke(context)
    report("Bathroom", %{"humidity" => 0.8, "smoke" => true})

    {:ok, view, _html} = live(context.conn, ~p"/rules/#{id}")
    assert has_element?(view, "#line-s [id^=condition]", ~r/Holds:\s+now: Smoke/)
    assert has_element?(view, "#line-s [id^=setting]:has(.badge)", "Decides")
    assert has_element?(view, "#line-s [id^=setting]", "but rule 1, line 1 comes first")

    # What is still to be filled in keeps no other part from saying what it reads.
    view |> element("#line-s button", "Add condition") |> render_click()
    assert has_element?(view, "#line-s [id^=condition]", "now: Smoke")
    refute has_element?(view, "#line-s", "Holds:")

    {:ok, view, _html} = live(context.conn, ~p"/rules/#{low}")
    lines = %{"0" => %{"conditions" => %{"0" => %{"until" => "90"}}}}
    view |> form("#rule-form", rule: %{"lines" => lines}) |> render_change()
    assert has_element?(view, "#line-a", "It would end before it starts.")
    assert has_element?(view, "#rule-error", "Line 1: It would end before it starts.")
    refute has_element?(view, "#rule-error[role=alert]")
    view |> form("#rule-form") |> render_submit()
    assert has_element?(view, "#rule-error[role=alert]")
  end

  test "groups what can be chosen by area", context do
    # A new one, as Home remembers a device longer than the database of a test.
    uid = "upstairs-#{System.unique_integer([:positive])}"
    Home.announce(@entry, %{uid: uid, name: "Fan", capabilities: [%{key: "h", kind: "humidity"}]})
    {:ok, area} = Home.add_area("Upstairs")
    :ok = Home.describe(id(uid), %{"area_id" => area.id})
    {:ok, view, _html} = live(context.conn, ~p"/rules/new")

    # Another device has this name too, so here it has its area.
    group = "#line-#{hd(line_ids(view))} [id^=condition] optgroup[label=Upstairs] option"
    assert has_element?(view, group, "Upstairs · Fan · Humidity")
    assert has_element?(view, "[id^=condition] optgroup[label='No area'] option", "Curtain · ")
    # No groups when nothing in the list has an area.
    assert has_element?(view, "[id^=setting] option", "Curtain · ")
    refute has_element?(view, "[id^=setting] optgroup")
  end

  test "keeps what was filled in when the page starts afresh via standard form recovery",
       context do
    saved = create(context)
    {:ok, view, _html} = live(context.conn, ~p"/rules/#{saved.id}")
    view |> element("button", "Add line") |> render_click()
    view |> element("#otherwise button", "Add device") |> render_click()
    [added] = line_ids(view) -- ["a"]
    view |> element("#line-#{added} button", "Move up") |> render_click()
    [setting] = settings(view, added)

    # Verify the rendered form emits hidden ID inputs that LiveView replays on reconnect.
    assert has_element?(
             view,
             ~s(input[type="hidden"][name="rule[lines][0][id]"][value="#{added}"])
           )

    assert has_element?(
             view,
             ~s(input[type="hidden"][name="rule[lines][0][settings][0][id]"][value="#{setting}"])
           )

    # Simulate LiveView's standard phx-change recovery replaying the DOM inputs
    # into a freshly mounted LiveView after reconnect.
    recovered_params = %{
      "lines" => %{
        "0" => %{
          "id" => added,
          "settings" => %{
            "0" => %{"id" => setting, "of" => "#{context.fan}/fan_speed", "value" => "35"}
          },
          "conditions" => %{"0" => %{"id" => "c1", "of" => ""}}
        },
        "1" => %{
          "id" => "a",
          "settings" => %{
            "0" => %{"id" => "s2", "of" => "#{context.fan}/fan_speed", "value" => "80"}
          },
          "conditions" => %{
            "0" => %{
              "id" => "c2",
              "of" => "#{context.bathroom}/humidity",
              "compare" => "above",
              "than" => "70",
              "until" => "60"
            }
          }
        }
      },
      "otherwise" => %{
        "0" => %{"id" => "o1", "of" => "#{context.fan}/fan_speed", "value" => "20"},
        "1" => %{"id" => "o2", "of" => "", "value" => ""}
      }
    }

    {:ok, view, _html} = live(context.conn, ~p"/rules/#{saved.id}")
    refute has_element?(view, "#line-#{added}")

    render_hook(view, "change", %{"rule" => recovered_params})

    assert has_element?(view, "#line-#{added} legend", "Line 1")
    assert has_element?(view, "#setting-#{setting} input[value='35']")
    assert has_element?(view, "#line-a legend", "Line 2")
    assert [_, _] = settings(view, "otherwise")
  end

  test "says so when another rule decides, or the new one would go round", context do
    create_smoke(context)
    report("Bathroom", %{"smoke" => true})
    {:ok, view, _html} = live(context.conn, ~p"/rules/new")

    put = fn setting_params, condition_params ->
      line_params = %{
        "settings" => %{"0" => setting_params},
        "conditions" => %{"0" => condition_params}
      }

      view |> form("#rule-form", rule: %{"lines" => %{"0" => line_params}}) |> render_change()
    end

    put.(%{"of" => "#{context.fan}/fan_speed"}, %{"of" => "#{context.bathroom}/humidity"})
    put.(%{"value" => "80"}, %{"than" => "40", "until" => "30"})
    assert has_element?(view, "#rule-preview", "Saving changes nothing now.")
    assert has_element?(view, "#rule-preview", "Fan now follows rule 1, line 1.")

    # The smoke rule sets the curtain, but on the smoke, so the fan can follow
    # the curtain until the curtain follows the fan.
    put.(%{}, %{"of" => "#{context.curtain}/position"})
    put.(%{}, %{"than" => "50", "until" => "50"})
    refute has_element?(view, "#rule-preview", "it could keep switching")

    fan_on = %{"of" => [context.fan, "fan_speed"], "than" => 0.5, "margin" => 0}
    set = %{context.curtain => %{"position" => 0}}
    create([%{"id" => "b", "if" => %{"above" => fan_on}, "set" => set}], %{})
    put.(%{}, %{})
    assert has_element?(view, "#rule-preview", "it could keep switching")
  end

  test "creates, shows, edits, and links a when button rule with toggle action", context do
    Home.announce(@entry, %{
      uid: "WallButton",
      name: "WallButton",
      capabilities: [%{key: "button", kind: "button"}]
    })

    Home.announce(@entry, %{
      uid: "HallLamp",
      name: "HallLamp",
      capabilities: [%{key: "on", kind: "on"}]
    })

    Home.available(@entry, "WallButton", true)
    Home.available(@entry, "HallLamp", true)
    btn = id("WallButton")
    lamp = id("HallLamp")

    {:ok, view, _html} = live(context.conn, ~p"/rules/new")
    assert has_element?(view, "#rule-kind-switcher")
    view |> element("#rule-kind-when") |> render_click()

    view
    |> form("#rule-form", rule: %{"on_of" => "#{btn}/button"})
    |> render_change()

    view
    |> form("#rule-form", rule: %{"on_event" => "press"})
    |> render_change()

    view
    |> form("#rule-form", rule: %{"actions" => %{"0" => %{"of" => "#{lamp}/on"}}})
    |> render_change()

    view
    |> form("#rule-form", rule: %{"actions" => %{"0" => %{"value" => "toggle"}}})
    |> render_change()

    assert has_element?(view, "#rule-preview", "When WallButton · Button is Pressed.")

    {:ok, rules_view, _html} =
      view
      |> form("#rule-form", rule: %{})
      |> render_submit()
      |> follow_redirect(context.conn)

    [saved] = Rules.list()
    assert has_element?(rules_view, "#rule-#{saved.id}", "When WallButton · Button is Pressed")
    assert has_element?(rules_view, "#rule-#{saved.id}", "Switch: toggle")

    # DeviceLive shows "Used by" on both the trigger button and target lamp.
    {:ok, btn_view, _html} = live(context.conn, ~p"/devices/#{btn}")
    assert has_element?(btn_view, "#device-rules a[href='/rules#rule-#{saved.id}']", "rule 1")

    {:ok, lamp_view, _html} = live(context.conn, ~p"/devices/#{lamp}")
    assert has_element?(lamp_view, "#device-rules a[href='/rules#rule-#{saved.id}']", "rule 1")

    # Edit round-trip preserves the trigger and toggle action.
    {:ok, edit_view, _html} = live(context.conn, ~p"/rules/#{saved.id}")
    assert has_element?(edit_view, "#when-trigger")
    assert has_element?(edit_view, "#rule-preview", "When WallButton · Button is Pressed.")
  end
end
