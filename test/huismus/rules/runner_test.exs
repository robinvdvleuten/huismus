defmodule Huismus.Rules.RunnerTest do
  # The Itho's broker listens on one fixed port, and Huismus.Home is shared.
  use Huismus.DataCase, async: false

  import ExUnit.CaptureLog
  import Huismus.MqttCase

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.Runner

  @entry "runner-test"

  setup do
    Agent.update(Huismus.Itho, &%{&1 | uid: nil, online: nil, speed: nil})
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

  defp create(context, changes \\ %{}) do
    humid = %{"of" => [context.bathroom, "humidity"], "than" => 0.7, "margin" => 0.1}

    json = %{
      "version" => 1,
      "kind" => "while",
      "target" => %{"device" => context.itho, "keys" => ["fan_speed"]},
      "lines" => [%{"id" => "a", "if" => %{"above" => humid}, "set" => %{"fan_speed" => 0.8}}],
      "otherwise" => %{"fan_speed" => 0.2}
    }

    {:ok, saved} = Rules.create(Map.merge(json, changes))
    saved
  end

  defp start(opts \\ []) do
    start_supervised!({Runner, Keyword.merge([tick_ms: 20, retry_ms: 60_000], opts)})
  end

  defp results(rule), do: for(d <- Rules.decisions(rule.id), do: {d.line, d.result})

  # A decision and its result each say so.
  defp await(rule, results, tries \\ 100) do
    if results(rule) != results and tries > 0 do
      Process.sleep(20)
      await(rule, results, tries - 1)
    else
      assert results(rule) == results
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
    await(rule, [{nil, "already"}])
    refute_sent()

    humidity(context, 0.72)
    assert_sent(204)
    await(rule, [{"a", nil}, {nil, "already"}])
    reports(context.addon, 204)
    await(rule, [{"a", "set"}, {nil, "already"}])

    assert [%{set: %{"fan_speed" => 0.8}, lines: %{"a" => "holds"}, values: values}, _] =
             Rules.decisions(rule.id)

    assert values == %{context.bathroom => %{"humidity" => 0.72}}

    humidity(context, 0.65)
    refute_sent()
    humidity(context, 0.55)
    assert_sent(51)
  end

  test "leaves a setting by hand alone, also after a restart", context do
    rule = create(context)
    humidity(context, 0.8)
    start()
    assert_sent(204)
    reports(context.addon, 204)
    await(rule, [{"a", "set"}])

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
    rule = create(context)
    start()
    await(rule, [{nil, "already"}])

    publish(context.addon, "itho/lwt", "offline")
    assert_receive {:availability_changed, %{available: false}}
    humidity(context, 0.8)
    refute_sent()
    await(rule, [{"a", nil}, {nil, "already"}])

    # Also when Huismus restarts in between.
    stop_supervised!(Runner)
    start()
    refute_sent()

    online(context.addon, context.itho)
    assert_sent(204)
    reports(context.addon, 204)
    await(rule, [{"a", "set"}, {nil, "already"}])
  end

  test "is done when the device has the value after a setting that did not arrive", context do
    # Online, but nobody listens.
    :ok = MqttX.Client.unsubscribe(context.addon, "itho/cmd")
    humidity(context, 0.8)
    rule = create(context)
    start()
    await(rule, [{"a", nil}])
    refute_sent()

    reports(context.addon, 204)
    await(rule, [{"a", "set"}])
  end

  test "tries three times when the device does not report it, and then gives up", context do
    humidity(context, 0.8)
    rule = create(context)

    log =
      capture_log(fn ->
        start(retry_ms: 50)
        for _ <- 1..3, do: assert_sent(204)
        await(rule, [{"a", "unconfirmed"}])
        refute_sent()
      end)

    assert log =~ "gave up"
  end

  test "keeps a line as it was while its sensor is gone", context do
    humidity(context, 0.8)
    rule = create(context)
    start()
    assert_sent(204)
    reports(context.addon, 204)
    await(rule, [{"a", "set"}])

    Home.available(@entry, context.sensor, false)
    refute_sent()
    assert results(rule) == [{"a", "set"}]
  end

  test "follows changes to the rules", context do
    start()
    humidity(context, 0.8)
    rule = create(context)
    assert_sent(204)
    reports(context.addon, 204)
    await(rule, [{"a", "set"}])

    # Another value for the line that wins is set at once.
    rule = Repo.reload!(rule)
    json = put_in(rule.rule, ["lines", Access.at(0), "set", "fan_speed"], 0.6)
    {:ok, rule} = Rules.update(rule, json)
    assert_sent(153)
    reports(context.addon, 153)
    await(rule, [{"a", "set"}, {"a", "set"}])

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
        rule = create(context)
        start()
        await(rule, [{nil, "already"}])

        for n <- 1..10 do
          humidity(context, if(rem(n, 2) == 1, do: 0.8, else: 0.5))
          Process.sleep(30)
        end

        assert length(Rules.decisions(rule.id)) == 5
      end)

    assert log |> String.split("changed too often") |> length() == 2
  end

  test "keeps the latest fifty decisions", context do
    rule = create(context)
    old = %Rules.Decision{rule_id: rule.id, at: ~U[2026-01-01 00:00:00Z], lines: %{}, values: %{}}
    for _ <- 1..60, do: Repo.insert!(old)

    start()
    assert_receive {:rule_ran, _}
    decisions = Rules.decisions(rule.id)
    assert length(decisions) == 50
    assert hd(decisions).at != old.at
  end

  test "runs the other rules next to one it cannot read", context do
    Repo.insert!(%Rules.SavedRule{rule: %{"version" => 2, "kind" => "when"}})
    create(context)
    humidity(context, 0.8)

    log =
      capture_log(fn ->
        start()
        assert_sent(204)
      end)

    assert log =~ "cannot be read"
  end
end
