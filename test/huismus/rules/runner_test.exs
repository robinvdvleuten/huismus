defmodule Huismus.Rules.RunnerTest do
  # The Itho's broker listens on one fixed port, and Huismus.Home is shared.
  use Huismus.DataCase, async: false

  import ExUnit.CaptureLog
  import Huismus.MqttCase

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.Runner

  @entry "runner-test"

  setup do
    Huismus.Itho.reset()
    Home.disconnected("itho")

    on_exit(fn ->
      Home.remove_entry("itho")
      Home.remove_entry(@entry)
    end)

    {:ok, addon} = connect()
    disconnect_on_exit(addon)
    {:ok, _} = MqttX.Client.subscribe(addon, "itho/cmd")

    # Another unit each time, as Home keeps what it knows of one.
    hwid = "58:2A:BD:#{System.unique_integer([:positive])}"
    sensor = "s#{System.unique_integer([:positive])}"
    capabilities = [%{key: "humidity", kind: "humidity"}, %{key: "smoke", kind: "smoke"}]

    Home.subscribe()
    publish(addon, "itho/deviceinfo", ~s|{"itho_devtype":"CVE","add-on_hwid":"#{hwid}"}|)
    assert_receive {:device_updated, itho}
    reports(addon, 51)
    online(addon, itho)

    Home.announce(@entry, %{uid: sensor, name: "Bathroom", capabilities: capabilities})
    %{id: bathroom} = Enum.find(Home.devices(), &(&1.uid == sensor))
    Home.available(@entry, sensor, true)
    Home.report(@entry, sensor, %{"humidity" => 0.5, "smoke" => false})

    Rules.subscribe()
    %{addon: addon, itho: itho, bathroom: bathroom, sensor: sensor}
  end

  defp publish(addon, topic, payload), do: :ok = MqttX.Client.publish(addon, topic, payload)
  defp reports(addon, speed), do: publish(addon, "itho/state", "#{speed}")

  defp online(addon, itho) do
    publish(addon, "itho/lwt", "online")
    assert_receive {:availability_changed, %{device_id: ^itho, available: true}}
  end

  defp humidity(context, value), do: Home.report(@entry, context.sensor, %{"humidity" => value})

  defp fan(context, speed), do: %{context.itho => %{"fan_speed" => speed}}

  defp create(context, changes \\ %{}) do
    humid = %{"of" => [context.bathroom, "humidity"], "than" => 0.7, "margin" => 0.1}

    json = %{
      "version" => 1,
      "kind" => "while",
      "lines" => [%{"id" => "a", "if" => %{"above" => humid}, "set" => fan(context, 0.8)}],
      "otherwise" => fan(context, 0.2)
    }

    {:ok, saved} = Rules.save(Map.merge(json, changes))
    saved
  end

  defp start(opts \\ []) do
    start_supervised!({Runner, Keyword.merge([tick_ms: 20, retry_ms: 60_000], opts)})
  end

  defp results(context),
    do: for(d <- Rules.decisions(context.itho), do: {d.line, d.result})

  # A decision and its result each say so.
  defp await(context, expected) do
    if results(context) == expected do
      :ok
    else
      receive do
        :rules_ran -> await(context, expected)
      after
        2_000 -> assert results(context) == expected
      end
    end
  end

  defp assert_sent(speed) do
    assert_receive {:mqtt, "itho/cmd", payload}, 1_000
    assert JSON.decode!(payload) == %{"speed" => speed}
  end

  defp refute_sent, do: refute_receive({:mqtt, "itho/cmd", _}, 150)

  test "sets the device when another line wins, and says why", context do
    rule = create(context)
    start()

    # It has that speed already.
    await(context, [{nil, "already"}])
    refute_sent()

    humidity(context, 0.72)
    assert_sent(204)
    await(context, [{"a", nil}, {nil, "already"}])
    reports(context.addon, 204)
    await(context, [{"a", "set"}, {nil, "already"}])

    assert [%{set: %{"fan_speed" => 0.8}, rule_id: id, values: values}, _] =
             Rules.decisions(context.itho)

    assert id == rule.id
    assert values == %{context.bathroom => %{"humidity" => 0.72}}

    humidity(context, 0.65)
    refute_sent()
    humidity(context, 0.55)
    assert_sent(51)
  end

  test "leaves a setting by hand alone, also after a restart", context do
    create(context)
    humidity(context, 0.8)
    start()
    assert_sent(204)
    reports(context.addon, 204)
    await(context, [{"a", "set"}])

    reports(context.addon, 100)
    humidity(context, 0.78)
    refute_sent()

    stop_supervised!(Runner)
    start()
    humidity(context, 0.79)
    refute_sent()

    # Until another line wins.
    humidity(context, 0.5)
    assert_sent(51)
  end

  test "waits for a device that cannot be reached", context do
    create(context)
    start()
    await(context, [{nil, "already"}])

    publish(context.addon, "itho/lwt", "offline")
    assert_receive {:availability_changed, %{available: false}}
    humidity(context, 0.8)
    refute_sent()
    await(context, [{"a", nil}, {nil, "already"}])

    # Also when Huismus restarts in between.
    stop_supervised!(Runner)
    start()
    refute_sent()

    online(context.addon, context.itho)
    assert_sent(204)
    reports(context.addon, 204)
    await(context, [{"a", "set"}, {nil, "already"}])
  end

  test "is done when the device has the value after a setting that did not arrive", context do
    # Online, but nobody listens.
    :ok = MqttX.Client.unsubscribe(context.addon, "itho/cmd")
    humidity(context, 0.8)
    create(context)
    start()
    await(context, [{"a", nil}])
    refute_sent()

    reports(context.addon, 204)
    await(context, [{"a", "set"}])
  end

  test "tries three times when the device does not report it, and then gives up", context do
    humidity(context, 0.8)
    create(context)

    log =
      capture_log(fn ->
        start(retry_ms: 50)
        for _ <- 1..3, do: assert_sent(204)
        await(context, [{"a", "unconfirmed"}])
        refute_sent()
      end)

    assert log =~ "gave up"
  end

  test "keeps a line as it was while its sensor is gone", context do
    humidity(context, 0.8)
    create(context)
    start()
    assert_sent(204)
    reports(context.addon, 204)
    await(context, [{"a", "set"}])

    Home.available(@entry, context.sensor, false)
    refute_sent()
    assert results(context) == [{"a", "set"}]
  end

  test "follows changes to the rules", context do
    start()
    humidity(context, 0.8)
    rule = create(context)
    assert_sent(204)
    reports(context.addon, 204)
    await(context, [{"a", "set"}])

    # Another value for the line that wins is set at once.
    rule = Repo.reload!(rule)
    json = put_in(rule.rule, ["lines", Access.at(0), "set", context.itho, "fan_speed"], 0.6)
    {:ok, rule} = Rules.save(rule, json)
    assert_sent(153)
    reports(context.addon, 153)
    await(context, [{"a", "set"}, {"a", "set"}])

    {:ok, rule} = Rules.enable(rule, false)
    humidity(context, 0.5)
    refute_sent()

    # Turned on, it sets the device again.
    {:ok, rule} = Rules.enable(rule, true)
    assert_sent(51)

    {:ok, _} = Rules.delete(rule)
    humidity(context, 0.8)
    refute_sent()
  end

  test "stops a rule that changes all the time", context do
    log =
      capture_log(fn ->
        create(context)
        start()
        await(context, [{nil, "already"}])

        for n <- 1..10 do
          humidity(context, if(rem(n, 2) == 1, do: 0.8, else: 0.5))
          _ = :sys.get_state(Runner)
        end

        assert length(Rules.decisions(context.itho)) == 5
      end)

    assert log |> String.split("too often in a minute") |> length() == 2
  end

  test "goes on after a while with one that changed all the time", context do
    capture_log(fn ->
      create(context)
      start(changes_ms: 500)
      await(context, [{nil, "already"}])

      for n <- 1..9 do
        humidity(context, if(rem(n, 2) == 1, do: 0.8, else: 0.5))
        _ = :sys.get_state(Runner)
      end

      # The fifth is the last that counts, until the time is over.
      assert length(results(context)) == 5
      await_wanted(context, 0.8)
      reports(context.addon, 204)
      assert [{"a", "set"} | _] = await_finished(context)
    end)
  end

  defp await_finished(context) do
    case results(context) do
      [{_line, nil} | _] ->
        receive do
          :rules_ran -> await_finished(context)
        after
          2_000 -> results(context)
        end

      results ->
        results
    end
  end

  test "does not take what a device reported before the last setting for its answer", context do
    create(context)
    start()
    await(context, [{nil, "already"}])

    # It still reports 20 % when that is wanted again, but is on its way to 80 %.
    humidity(context, 0.8)
    assert_sent(204)
    humidity(context, 0.5)
    assert_sent(51)
  end

  test "keeps the latest fifty decisions", context do
    create(context)
    old = %Rules.Decision{device_id: context.itho, at: ~U[2026-01-01 00:00:00Z], values: %{}}
    for _ <- 1..60, do: Repo.insert!(old)

    start()
    assert_receive :rules_ran
    decisions = Rules.decisions(context.itho)
    assert length(decisions) == 50
    assert hd(decisions).at != old.at
  end

  test "runs the other rules next to one it cannot read", context do
    Repo.insert!(%Rules.SavedRule{rule: %{"version" => 2, "kind" => "when"}, position: 1})
    create(context)
    humidity(context, 0.8)

    log =
      capture_log(fn ->
        start()
        assert_sent(204)
      end)

    assert log =~ "cannot be read"
  end

  test "keeps an alarm that is gone over a restart", context do
    alarm = {context.bathroom, "smoke"}
    smoke = %{"is" => %{"of" => [context.bathroom, "smoke"], "value" => true}}
    create(context, %{"lines" => [%{"id" => "s", "if" => smoke, "set" => fan(context, 0.8)}]})
    Home.report(@entry, context.sensor, %{"smoke" => true})
    start()
    assert_sent(204)
    reports(context.addon, 204)
    await(context, [{"s", "set"}])

    Home.available(@entry, context.sensor, false)
    stop_supervised!(Runner)
    start()
    refute_sent()
    assert %{alarms: [^alarm]} = Rules.memory()
    assert results(context) == [{"s", "set"}]

    Home.report(@entry, context.sensor, %{"smoke" => false})
    Home.available(@entry, context.sensor, true)
    assert_sent(51)
    assert %{alarms: []} = Rules.memory()
  end

  describe "a line that sets two devices" do
    setup context do
      # The curtain belongs to nobody that answers; the test does.
      uid = "c#{System.unique_integer([:positive])}"
      position = %{key: "position", kind: "position"}
      Home.announce(@entry, %{uid: uid, name: "Curtain", capabilities: [position]})
      %{id: curtain} = Enum.find(Home.devices(), &(&1.uid == uid))
      Home.available(@entry, uid, true)
      Home.report(@entry, uid, %{"position" => 0.5})

      humid = %{"of" => [context.bathroom, "humidity"], "than" => 0.7, "margin" => 0.1}
      set = Map.put(fan(context, 0.8), curtain, %{"position" => 0})
      line = %{"id" => "a", "if" => %{"above" => humid}, "set" => set}
      %{curtain: curtain, curtain_uid: uid, lines: %{"lines" => [line]}}
    end

    defp of(device), do: for(d <- Rules.decisions(device), do: {d.line, d.result})

    test "sets each on its own, also when one cannot be reached", context do
      Home.available(@entry, context.curtain_uid, false)
      create(context, context.lines)
      start()
      await(context, [{nil, "already"}])

      humidity(context, 0.8)
      assert_sent(204)
      reports(context.addon, 204)
      await(context, [{"a", "set"}, {nil, "already"}])
      assert of(context.curtain) == [{"a", nil}, {nil, "left"}]

      # The fan is changed by hand, and stays so when the curtain returns.
      reports(context.addon, 100)
      Home.report(@entry, context.curtain_uid, %{"position" => 0})
      Home.available(@entry, context.curtain_uid, true)
      assert_receive {:availability_changed, %{available: true}}
      refute_sent()
      assert [{"a", "already"}, _] = of(context.curtain)
      assert [%{done: true}, %{done: true}] = Map.values(Rules.memory().devices)
    end

    test "gives one back to a lower rule, and only that one", context do
      Home.report(@entry, context.curtain_uid, %{"position" => 0})
      top = create(context, context.lines)
      smoke = %{"is" => %{"of" => [context.bathroom, "smoke"], "value" => false}}
      line = %{"id" => "b", "if" => smoke, "set" => fan(context, 0.4)}
      low = create(context, %{"lines" => [line]})
      humidity(context, 0.8)
      start()
      assert_sent(204)
      reports(context.addon, 204)
      await(context, [{"a", "set"}])

      # A rule that moves counts at once.
      Rules.move_up(low)
      assert_sent(102)
      reports(context.addon, 102)
      await(context, [{"b", "set"}, {"a", "set"}])
      assert [{"a", "already"}] = of(context.curtain)

      {:ok, _} = Rules.enable(low, false)
      assert_sent(204)
      {:ok, _} = Rules.delete(top)
      refute_sent()
      assert Rules.memory().devices == %{}
    end
  end

  test "does not count what the user changes as changing too often", context do
    humidity(context, 0.8)
    rule = create(context)
    start()
    assert_sent(204)

    Enum.reduce([0.1, 0.3, 0.5, 0.7, 0.9, 0.6], rule, fn speed, rule ->
      json = put_in(rule.rule, ["lines", Access.at(0), "set"], fan(context, speed))
      {:ok, rule} = Rules.save(rule, json)
      rule
    end)

    reports(context.addon, 204)
    reports(context.addon, 153)
    await_wanted(context, 0.6)
  end

  defmodule FakeSwitch do
    @behaviour Huismus.Integration
    def configured?, do: true
    def manifest, do: %{id: "when-runner-test", name: "When Test", kinds: []}
    def child_spec(_opts), do: %{id: __MODULE__, start: {Agent, :start_link, [fn -> :ok end]}}

    def command(_entry, uid, values) do
      if pid = Process.get(:when_test_pid) || :persistent_term.get({__MODULE__, :pid}, nil) do
        send(pid, {:switch_cmd, uid, values})
      end

      :ok
    end
  end

  test "triggers when rule on repeated button presses, toggles boolean, and honors guard" do
    entry = "when-runner-test"
    :persistent_term.put({FakeSwitch, :pid}, self())

    on_exit(fn ->
      :persistent_term.erase({FakeSwitch, :pid})
      Home.remove_entry(entry)
    end)

    Home.register_entry(entry, FakeSwitch)

    Home.announce(entry, %{
      uid: "btn",
      name: "Button",
      capabilities: [%{key: "button", kind: "button"}]
    })

    Home.announce(entry, %{uid: "lamp", name: "Lamp", capabilities: [%{key: "on", kind: "on"}]})

    Home.announce(entry, %{
      uid: "mode",
      name: "Mode",
      capabilities: [%{key: "occupancy", kind: "occupancy"}]
    })

    Home.available(entry, "btn", true)
    Home.available(entry, "lamp", true)
    Home.available(entry, "mode", true)

    btn = Enum.find(Home.devices(), &(&1.entry == entry and &1.uid == "btn")).id
    lamp = Enum.find(Home.devices(), &(&1.entry == entry and &1.uid == "lamp")).id
    mode = Enum.find(Home.devices(), &(&1.entry == entry and &1.uid == "mode")).id

    {:ok, saved} =
      Rules.save(%{
        "version" => 1,
        "kind" => "when",
        "on" => %{"of" => [btn, "button"], "event" => "press"},
        "if" => %{"is" => %{"of" => [mode, "occupancy"], "value" => true}},
        "do" => %{lamp => %{"on" => %{"toggle" => true}}}
      })

    start()

    # Guard false: button press does nothing.
    Home.report(entry, "mode", %{"occupancy" => false})
    Home.report(entry, "btn", %{"button" => "press"})
    _ = :sys.get_state(Runner)
    refute_receive {:switch_cmd, _, _}, 50

    # Guard true and lamp state unknown (nil): toggles to true.
    Home.report(entry, "mode", %{"occupancy" => true})
    Home.report(entry, "btn", %{"button" => "press"})
    assert_receive {:switch_cmd, "lamp", %{"on" => true}}, 1_000

    # Lamp reports true; repeated "press" toggles to false.
    Home.report(entry, "lamp", %{"on" => true})
    Home.report(entry, "btn", %{"button" => "press"})
    assert_receive {:switch_cmd, "lamp", %{"on" => false}}, 1_000

    # Decisions recorded with rule_id and line "when".
    _ = :sys.get_state(Runner)
    decisions = Rules.decisions(lamp)
    assert length(decisions) == 2
    assert Enum.all?(decisions, &(&1.rule_id == saved.id and &1.line == "when"))
  end

  defp await_wanted(context, speed) do
    wanted = Rules.memory().devices[context.itho].set

    if wanted == %{"fan_speed" => speed} do
      :ok
    else
      receive do
        :rules_ran -> await_wanted(context, speed)
      after
        2_000 -> assert wanted == %{"fan_speed" => speed}
      end
    end
  end
end
