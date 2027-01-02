defmodule Huismus.BackupTest do
  use Huismus.DataCase, async: false

  import Bitwise

  alias Huismus.Backup

  test "creates a consistent 0600 SQLite backup via VACUUM INTO" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "huismus-backup-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    src = Path.join(dir, "src.db")
    dest = Path.join(dir, "out/backup.db")

    {:ok, conn} = Exqlite.Sqlite3.open(src)
    :ok = Exqlite.Sqlite3.execute(conn, "CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT)")
    :ok = Exqlite.Sqlite3.execute(conn, "INSERT INTO notes (id, body) VALUES (1, 'keep me')")
    :ok = Exqlite.Sqlite3.close(conn)

    assert :ok = Backup.create_file(dest, database: src)

    stat = File.stat!(dest)
    assert (stat.mode &&& 0o777) == 0o600
    assert <<"SQLite format 3", 0, _rest::binary>> = File.read!(dest)

    {:ok, verify} = Exqlite.Sqlite3.open(dest)
    {:ok, stmt} = Exqlite.Sqlite3.prepare(verify, "SELECT body FROM notes WHERE id = 1")
    assert {:row, ["keep me"]} = Exqlite.Sqlite3.step(verify, stmt)
    :ok = Exqlite.Sqlite3.release(verify, stmt)
    :ok = Exqlite.Sqlite3.close(verify)
  end

  test "snapshot_bytes returns valid SQLite bytes and removes its temp file" do
    dir =
      Path.join(
        System.tmp_dir!(),
        "huismus-snap-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    src = Path.join(dir, "src.db")
    {:ok, conn} = Exqlite.Sqlite3.open(src)
    :ok = Exqlite.Sqlite3.execute(conn, "CREATE TABLE t (x INTEGER)")
    :ok = Exqlite.Sqlite3.close(conn)

    before_files = MapSet.new(Path.wildcard(Path.join(System.tmp_dir!(), "huismus-backup-*.db")))
    bytes = Backup.snapshot_bytes(database: src)
    after_files = MapSet.new(Path.wildcard(Path.join(System.tmp_dir!(), "huismus-backup-*.db")))

    assert <<"SQLite format 3", 0, _rest::binary>> = bytes
    assert after_files == before_files
  end

  test "formats timestamped backup filenames" do
    assert Backup.filename(~U[2027-01-02 12:34:56Z]) == "huismus-20270102-123456.db"
  end
end
