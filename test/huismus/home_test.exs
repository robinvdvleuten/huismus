defmodule Huismus.HomeTest do
  # Huismus.Home is one process for the whole app.
  use Huismus.DataCase, async: false

  alias Huismus.Home

  @entry "test"

  setup do
    Home.subscribe()
    on_exit(fn -> Home.remove_entry(@entry) end)

    Home.announce(@entry, %{uid: "hub", name: "Hub", capabilities: []})

    Home.announce(@entry, %{
      uid: "t1",
      name: "T1",
      via: "hub",
      capabilities: [%{key: "humidity", kind: "humidity"}, %{key: "battery", kind: "battery"}]
    })

    Home.announce(@entry, %{
      uid: "shade",
      name: "Shade",
      capabilities: [
        %{key: "position", kind: "position", max: 0.9},
        %{key: "locked", kind: "position", settable: false},
        %{key: "glow", kind: "glow"}
      ]
    })

    # Home keeps what an earlier test left them at.
    for uid <- ["hub", "t1", "shade"], do: Home.available(@entry, uid, true)
    :ok
  end

  defp device(name), do: Enum.find(Home.devices(), &(&1.entry == @entry and &1.name == name))

  test "keeps the latest measurement and says when it changed" do
    %{id: id} = device("T1")
    at = ~U[2026-12-19 12:00:00Z]

    Home.report(@entry, "t1", %{"humidity" => 0.74}, at)
    assert_receive {:state_changed, %{device_id: ^id, key: "humidity", old: nil, new: 0.74}}

    # The same value again changes nothing but when it was last reported.
    Home.report(@entry, "t1", %{"humidity" => 0.74}, DateTime.add(at, 60))
    refute_receive {:state_changed, _}, 50

    # A measurement older than the one it has is not taken.
    Home.report(@entry, "t1", %{"humidity" => 0.5}, DateTime.add(at, -60))
    # A value of the wrong type, or for a capability the device lacks, is dropped.
    Home.report(@entry, "t1", %{"battery" => "full", "smoke" => true}, DateTime.add(at, 120))
    refute_receive {:state_changed, _}, 50

    [humidity, battery] = device("T1").capabilities

    assert humidity.state == %{
             value: 0.74,
             last_changed: at,
             last_reported: DateTime.add(at, 60)
           }

    assert battery.state == nil
  end

  test "counts a device unreachable when its hub is" do
    Home.available(@entry, "hub", true)
    assert device("T1").available

    Home.available(@entry, "hub", false)
    refute device("T1").available
  end

  test "an entry without a connection has no reachable devices" do
    Home.disconnected(@entry)
    for name <- ["Hub", "T1", "Shade"], do: refute(device(name).available)

    # The devices behind the hub come back with it.
    Home.available(@entry, "hub", true)
    assert device("T1").available
    refute device("Shade").available
  end

  test "refuses a command before it reaches the integration" do
    %{id: id, capabilities: capabilities} = device("Shade")
    assert Enum.map(capabilities, & &1.key) == ["position", "locked"]

    assert Home.command("nope", %{"position" => 0.5}) == {:error, :unknown_device}
    assert Home.command(id, %{"glow" => 0.5}) == {:error, :unknown_capability}
    assert Home.command(id, %{"locked" => 0.5}) == {:error, :not_settable}
    assert Home.command(id, %{"position" => nil}) == {:error, :invalid_value}
    assert Home.command(id, %{"position" => "open"}) == {:error, :invalid_value}
    assert Home.command(id, %{"position" => 0.95}) == {:error, :out_of_range}

    Home.available(@entry, "shade", false)
    assert Home.command(id, %{"position" => 0.5}) == {:error, :unavailable}
  end

  test "gives a device the id it had before, per entry" do
    uid = "u#{System.unique_integer([:positive])}"
    Repo.insert!(%Home.Device{id: "dbefore", entry: @entry, uid: uid})
    Repo.insert!(%Home.Device{id: "dother", entry: "other", uid: uid})

    Home.announce(@entry, %{uid: uid, name: "Known", capabilities: []})
    assert device("Known").id == "dbefore"
  end

  test "marks the devices an entry no longer has as missing, and keeps their id" do
    %{id: id} = device("T1")
    Home.synced(@entry, ["hub"])
    assert %{id: ^id, status: :missing} = device("T1")

    Home.announce(@entry, %{uid: "t1", name: "T1", via: "hub", capabilities: []})
    assert %{id: ^id, status: :active} = device("T1")
  end
end
