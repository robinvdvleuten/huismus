defmodule Huismus.Matter.StorageTest do
  use Huismus.DataCase, async: false

  import ExUnit.CaptureLog

  alias Huismus.Matter.{Fabric, Storage}

  @secret <<0, 255, "private key", 0>>

  test "keeps values by key, as MatterEx asks" do
    assert Storage.get([], "matter/a") == :error
    assert Storage.put([], "matter/a", "old") == :ok
    assert Storage.put([], "matter/a", @secret) == :ok
    assert Storage.put([], "other", "b") == :ok

    assert Storage.get([], "matter/a") == {:ok, @secret}
    assert Storage.keys([], "matter/") == ["matter/a"]

    assert Storage.delete([], "matter/a") == :ok
    assert Storage.delete([], "matter/a") == :ok
    assert Storage.get([], "matter/a") == :error
  end

  test "keeps the values out of the logs" do
    level = Logger.level()
    on_exit(fn -> Logger.configure(level: level) end)
    Logger.configure(level: :debug)

    log =
      capture_log(fn ->
        Storage.put([], "matter/a", @secret)
        Storage.get([], "matter/a")
        Repo.query!("SELECT 1")
      end)

    # The query log is on, but not for these.
    assert log =~ "SELECT 1"
    refute log =~ "private key"
    refute inspect(Repo.get(Storage, "matter/a")) =~ "private key"
  end

  test "only its owner can read the database" do
    path = Repo.config()[:database]

    for file <- [path | Path.wildcard(path <> "-*")],
        do: assert(Bitwise.band(File.stat!(file).mode, 0o777) == 0o600)
  end

  @tag :tmp_dir
  test "takes over the files of older versions", %{tmp_dir: dir} do
    fabric = %{Fabric.new() | device: %{node_id: 1, fabric_index: 2}}
    File.write!(Path.join(dir, "fabric"), :erlang.term_to_binary(fabric))
    files = {MatterEx.Storage.FileSystem, dir: Path.join(dir, "bridge")}
    :ok = MatterEx.Storage.put(files, "huismus/setup", "setup")
    :ok = MatterEx.Storage.put(files, "matter/state", @secret)

    assert Storage.import_files(dir) == :ok

    assert Fabric.load_or_create() == {:ok, fabric}
    assert Storage.get("huismus/setup") == {:ok, "setup"}
    assert Storage.get("matter/state") == {:ok, @secret}
    # They stay, for going back to the older version.
    assert File.exists?(Path.join(dir, "fabric"))

    # A new install has none.
    assert Storage.import_files(Path.join(dir, "none")) == :ok
  end
end
