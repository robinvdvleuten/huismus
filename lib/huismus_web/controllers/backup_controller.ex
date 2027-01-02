defmodule HuismusWeb.BackupController do
  @moduledoc """
  Streams a consistent SQLite database snapshot as an authenticated download.
  """
  use HuismusWeb, :controller

  alias Huismus.Backup

  def create(conn, _params) do
    bytes = Backup.snapshot_bytes()

    conn
    |> put_resp_header("cache-control", "no-store")
    |> send_download({:binary, bytes},
      filename: Backup.filename(),
      content_type: "application/vnd.sqlite3"
    )
  end
end
