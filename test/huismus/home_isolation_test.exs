defmodule Huismus.HomeIsolationTest do
  use Huismus.DataCase, async: false

  alias Huismus.Home

  defmodule DummyIntegration do
    @behaviour Huismus.Integration

    @impl true
    def configured?, do: true

    @impl true
    def manifest do
      %{
        id: "dummy",
        name: "Dummy",
        kinds: [
          %{id: "dummy.mode", name: "Mode", type: :enum, values: ["eco", "boost"], settable: true}
        ]
      }
    end

    @impl true
    def child_spec(_opts), do: %{id: __MODULE__, start: {Task, :start_link, [fn -> :ok end]}}

    @impl true
    def command(entry, uid, values) do
      if pid = Process.get(:dummy_test_pid), do: send(pid, {:cmd, entry, uid, values})
      :ok
    end
  end

  test "isolated Home instances keep their own ETS state, entries, and custom kinds" do
    home = :"home_test_#{System.unique_integer([:positive])}"

    start_supervised!(
      {Home, name: home, topic: "home_test_#{System.unique_integer([:positive])}"}
    )

    :ok = Home.register_entry("dummy-1", DummyIntegration, home)

    :ok =
      Home.announce(
        "dummy-1",
        %{uid: "dev1", name: "Heater", capabilities: [%{key: "mode", kind: "dummy.mode"}]},
        home
      )

    :ok = Home.available("dummy-1", "dev1", true, home)

    # Visible in the isolated instance, completely absent from the global Home.
    assert [
             %{
               id: id,
               entry: "dummy-1",
               capabilities: [%{key: "mode", kind: %{id: "dummy.mode"}}]
             }
           ] =
             Home.devices(home)

    assert Home.device(id, home).name == "Heater"
    assert Home.device(id) == nil

    Process.put(:dummy_test_pid, self())
    assert Home.command(id, %{"mode" => "boost"}, home) == :ok
    assert_receive {:cmd, "dummy-1", "dev1", %{"mode" => "boost"}}
  end
end
