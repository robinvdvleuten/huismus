defmodule Huismus.BrokerTest do
  # The broker listens on one fixed port and Huismus.Itho is shared.
  use ExUnit.Case, async: false

  import Huismus.MqttCase

  @status ~s|{"temp":21.4,"hum":48.2,"Fan speed (rpm)":1020}|

  setup do
    Huismus.Itho.subscribe()
  end

  test "keeps what the add-on publishes" do
    {:ok, addon} = connect()
    disconnect_on_exit(addon)

    :ok = MqttX.Client.publish(addon, "itho/ithostatus", @status)
    assert_receive {:itho, %{status: %{"temp" => 21.4, "Fan speed (rpm)" => 1020}}}

    :ok = MqttX.Client.publish(addon, "itho/state", "120")
    assert_receive {:itho, %{state: 120}}
  end

  test "survives a payload that is not text" do
    {:ok, addon} = connect()
    disconnect_on_exit(addon)

    :ok = MqttX.Client.publish(addon, "itho/state", <<255, 0>>)
    assert_receive {:itho, %{log: [%{topic: "itho/state", payload: <<255, 0>>} | _]}}

    :ok = MqttX.Client.publish(addon, "itho/state", "121")
    assert_receive {:itho, %{state: 121}}
  end

  test "marks the add-on offline when its connection drops" do
    Process.flag(:trap_exit, true)
    {:ok, addon} = connect(will_topic: "itho/lwt", will_payload: "offline", will_retain: true)

    :ok = MqttX.Client.publish(addon, "itho/lwt", "online")
    assert_receive {:itho, %{online: true}}

    Process.exit(addon, :kill)
    assert_receive {:itho, %{online: false}}, 1_000
  end

  test "refuses a wrong password, a wrong username and no credentials" do
    Process.flag(:trap_exit, true)

    for credentials <- [[password: "wrong"], [username: "x"], [username: nil, password: nil]] do
      assert {:error, _reason} = connect(credentials)
    end
  end
end
