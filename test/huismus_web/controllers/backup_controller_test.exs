defmodule HuismusWeb.BackupControllerTest do
  # Toggles :password env for auth test.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  setup do
    orig = Application.get_env(:huismus, :password)

    on_exit(fn ->
      if orig,
        do: Application.put_env(:huismus, :password, orig),
        else: Application.delete_env(:huismus, :password)
    end)

    :ok
  end

  test "renders backup download form on /settings and streams a valid SQLite backup", %{
    conn: conn
  } do
    Application.delete_env(:huismus, :password)

    {:ok, view, _html} = live(conn, ~p"/settings")
    assert has_element?(view, "#backup-section")
    assert has_element?(view, "#backup-form")
    assert has_element?(view, "#download-backup")

    conn = post(conn, ~p"/settings/backup")
    assert conn.status == 200
    assert get_resp_header(conn, "cache-control") == ["no-store"]
    assert [ct] = get_resp_header(conn, "content-type")
    assert ct =~ "application/vnd.sqlite3"
    assert [cd] = get_resp_header(conn, "content-disposition")
    assert cd =~ ~r/huismus-\d{8}-\d{6}\.db/
    assert <<"SQLite format 3", 0, _rest::binary>> = conn.resp_body
  end

  test "requires login when HUISMUS_PASSWORD is set", %{conn: conn} do
    Application.put_env(:huismus, :password, "secret")

    unauth = post(conn, ~p"/settings/backup")
    assert redirected_to(unauth) == ~p"/login"

    authed =
      conn
      |> post(~p"/login", session: %{password: "secret"})
      |> recycle()
      |> post(~p"/settings/backup")

    assert authed.status == 200
    assert <<"SQLite format 3", 0, _rest::binary>> = authed.resp_body
  end
end
