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

    assert battery.state.value == nil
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

  test "sends nothing to a device its entry no longer has" do
    %{id: id} = device("Shade")
    Home.synced(@entry, ["hub", "t1"])
    assert Home.command(id, %{"position" => 0.5}) == {:error, :unavailable}
  end

  test "marks the devices an entry no longer has as missing, and keeps their id" do
    %{id: id} = device("T1")
    Home.synced(@entry, ["hub"])
    assert %{id: ^id, status: :missing} = device("T1")

    Home.announce(@entry, %{uid: "t1", name: "T1", via: "hub", capabilities: []})
    assert %{id: ^id, status: :active} = device("T1")
  end

  # The core outlives a test, but what a test saves does not: a uid of its own.
  defp announce_new(name) do
    uid = "u#{System.unique_integer([:positive])}"
    Home.announce(@entry, %{uid: uid, name: name, capabilities: []})
    Enum.find(Home.devices(), &(&1.uid == uid))
  end

  defp find(id), do: Enum.find(Home.devices(), &(&1.id == id))

  test "the user's name and area stay when the integration announces the device again" do
    %{id: id, uid: uid} = announce_new("Sensor T1")
    assert %{name: "Sensor T1", area: nil} = find(id)

    {:ok, area} = Home.add_area(" Bathroom ")
    assert Home.describe(id, %{"name" => " Humidity ", "area_id" => area.id}) == :ok
    assert_receive {:device_updated, ^id}

    Home.announce(@entry, %{uid: uid, name: "Sensor T2", capabilities: []})

    assert %{name: "Humidity", announced_name: "Sensor T2", area: %{name: "Bathroom"}} = find(id)
    # What a start reads.
    assert %{name: "Humidity", area_id: area_id} = Repo.get!(Home.Device, id)
    assert area_id == area.id

    # Without a name of the user's it follows the integration again.
    assert Home.describe(id, %{"name" => " ", "area_id" => ""}) == :ok
    assert %{name: "Sensor T2", area: nil} = find(id)
  end

  test "takes the name and area from the database at the first announcement" do
    {:ok, area} = Home.add_area("Garden")
    uid = "u#{System.unique_integer([:positive])}"
    Repo.insert!(%Home.Device{entry: @entry, uid: uid, name: "Frost", area_id: area.id})

    Home.announce(@entry, %{uid: uid, name: "Sensor", capabilities: []})
    assert %{area: %{name: "Garden"}} = device("Frost")
  end

  test "a device follows its area when that is renamed or deleted" do
    %{id: id} = announce_new("Sensor")
    {:ok, area} = Home.add_area("Bath")
    :ok = Home.describe(id, %{"area_id" => area.id})

    assert Home.rename_area(area.id, "Bathroom") == :ok
    assert_receive :areas_changed
    assert %{area: %{name: "Bathroom"}} = find(id)

    assert Home.delete_area(area.id) == :ok
    assert %{area: nil} = find(id)
    assert %{area_id: nil} = Repo.get!(Home.Device, id)
    # Twice, from another page.
    assert Home.delete_area(area.id) == :ok
    assert {:error, :unknown_area} = Home.rename_area(area.id, "Bath")
    assert {:error, _changeset} = Home.describe(id, %{"area_id" => area.id})
  end

  test "an area has a name that no other area has" do
    {:ok, garden} = Home.add_area("garden")
    {:ok, bathroom} = Home.add_area("Bathroom")
    assert Home.add_area("garden") == {:ok, garden}
    assert Enum.map(Home.areas(), & &1.name) == ["Bathroom", "garden"]

    assert {:error, _changeset} = Home.rename_area(bathroom.id, "garden")
    assert {:error, _changeset} = Home.add_area(" ")
    assert {:error, _changeset} = Home.add_area(nil)
    assert Home.describe("nope", %{"name" => "X"}) == {:error, :unknown_device}
  end

  test "broadcasts every event report even when the value repeats, and drops stale events" do
    uid = "btn-#{System.unique_integer([:positive])}"

    Home.announce(@entry, %{
      uid: uid,
      name: "Btn",
      capabilities: [%{key: "button", kind: "button"}]
    })

    %{id: id} = Enum.find(Home.devices(), &(&1.uid == uid))
    at = ~U[2026-12-19 12:00:00Z]

    Home.report(@entry, uid, %{"button" => "press"}, at)
    assert_receive {:state_changed, %{device_id: ^id, key: "button", old: nil, new: "press"}}

    # Same value again still broadcasts an event!
    Home.report(@entry, uid, %{"button" => "press"}, DateTime.add(at, 1))
    assert_receive {:state_changed, %{device_id: ^id, key: "button", old: "press", new: "press"}}

    # Stale event is ignored.
    Home.report(@entry, uid, %{"button" => "double_press"}, DateTime.add(at, -1))
    refute_receive {:state_changed, %{device_id: ^id, key: "button"}}, 50

    # Events cannot be commanded.
    assert Home.command(id, %{"button" => "press"}) == {:error, :not_settable}
  end

  test "matches numbers using explicit tolerance when a kind sets one" do
    alias Huismus.Home.Kind
    temp = Kind.of(%{kind: "target_temperature"})
    assert Kind.matches?(temp, 21.05, 21.0)
    refute Kind.matches?(temp, 21.2, 21.0)

    kelvin = Kind.of(%{kind: "color_temperature"})
    assert Kind.matches?(kelvin, 4020, 4000)
    refute Kind.matches?(kelvin, 4050, 4000)
  end
end
