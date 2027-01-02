defmodule Huismus.Backup do
  @moduledoc """
  Creates consistent, owner-readable (`0600`) SQLite backups using `VACUUM INTO`
  without stopping Huismus.
  """

  alias Huismus.Repo

  @doc "Suggested download filename for a backup taken at `now`."
  def filename(now \\ DateTime.utc_now()),
    do: "huismus-#{Calendar.strftime(now, "%Y%m%d-%H%M%S")}.db"

  @doc "Builds a snapshot into a temporary file, returns its binary contents, and deletes the file."
  def snapshot_bytes(opts \\ []) do
    tmp =
      Path.join(
        System.tmp_dir!(),
        "huismus-backup-#{System.unique_integer([:positive])}-#{:erlang.phash2(self())}.db"
      )

    try do
      :ok = create_file(tmp, opts)
      File.read!(tmp)
    after
      File.rm(tmp)
    end
  end

  @doc "Writes a consistent SQLite snapshot to `dest_path` with `0600` permissions."
  def create_file(dest_path, opts \\ []) when is_binary(dest_path) do
    File.mkdir_p!(Path.dirname(dest_path))
    _ = File.rm(dest_path)

    case Keyword.get(opts, :database) do
      nil ->
        try do
          Repo.query!("VACUUM INTO ?1", [dest_path])
        rescue
          error in Exqlite.Error ->
            if String.contains?(Exception.message(error), "within a transaction") do
              vacuum_via_exqlite(Repo.config()[:database], dest_path)
            else
              reraise error, __STACKTRACE__
            end
        end

      db_path ->
        vacuum_via_exqlite(db_path, dest_path)
    end

    File.chmod!(dest_path, 0o600)
    :ok
  end

  defp vacuum_via_exqlite(db_path, dest_path) do
    {:ok, conn} = Exqlite.Sqlite3.open(db_path)

    try do
      {:ok, stmt} = Exqlite.Sqlite3.prepare(conn, "VACUUM INTO ?1")

      try do
        :ok = Exqlite.Sqlite3.bind(stmt, [dest_path])
        :done = Exqlite.Sqlite3.step(conn, stmt)
      after
        Exqlite.Sqlite3.release(conn, stmt)
      end
    after
      Exqlite.Sqlite3.close(conn)
    end
  end
end
