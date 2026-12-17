defmodule Huismus.BrokerTest do
  # The broker listens on one fixed port and the test reads the global log.
  use ExUnit.Case, async: false

  @status ~s|{"temp":21.4,"hum":48.2,"Fan speed (rpm)":1020}|

  setup do
    :ok = :logger.add_handler(__MODULE__, __MODULE__, %{config: %{pid: self()}})
    on_exit(fn -> :logger.remove_handler(__MODULE__) end)
  end

  # :logger handler callback: forwards each line to the test process.
  def log(%{msg: {:string, line}}, %{config: %{pid: pid}}),
    do: send(pid, {:log, IO.chardata_to_string(line)})

  def log(_event, _config), do: :ok

  test "logs what the add-on publishes" do
    {:ok, addon} = connect()

    assert {:ok, [0]} = MqttX.Client.subscribe(addon, "itho/cmd", qos: 0)
    assert_receive {:log, "subscribed: itho/cmd"}

    :ok = MqttX.Client.publish(addon, "itho/ithostatus", @status)
    assert_receive {:log, "itho/ithostatus " <> @status}
  end

  test "survives a payload that is not text" do
    {:ok, addon} = connect()

    :ok = MqttX.Client.publish(addon, "itho/state", <<255, 0>>)
    assert_receive {:log, "itho/state <<255, 0>>"}

    :ok = MqttX.Client.publish(addon, "itho/state", "120")
    assert_receive {:log, "itho/state 120"}
  end

  test "logs the add-on as offline when its connection drops" do
    Process.flag(:trap_exit, true)
    {:ok, addon} = connect(will_topic: "itho/lwt", will_payload: "offline", will_retain: true)

    Process.exit(addon, :kill)
    assert_receive {:log, "itho/lwt offline"}, 1_000
  end

  test "refuses a wrong password, a wrong username and no credentials" do
    Process.flag(:trap_exit, true)

    for credentials <- [[password: "wrong"], [username: "x"], [username: nil, password: nil]] do
      assert {:error, _reason} = connect(credentials)
      assert_receive {:log, "refused, wrong username or password: " <> _}
    end

    refute_received {:log, "connected: " <> _}
  end

  # The add-on speaks MQTT 3.1.1, which is protocol version 4.
  defp connect(opts \\ []) do
    [
      host: "localhost",
      port: 18_830,
      client_id: "nrg-itho-test",
      protocol_version: 4,
      username: "itho",
      password: "test",
      await_connect: true
    ]
    |> Keyword.merge(opts)
    |> MqttX.Client.connect()
  end
end
