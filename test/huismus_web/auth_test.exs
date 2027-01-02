defmodule HuismusWeb.AuthTest do
  # Changes application :password config and global rate-limit ETS table.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias HuismusWeb.Auth

  setup do
    previous = Application.get_env(:huismus, :password)
    Auth.reset_rate_limit()

    on_exit(fn ->
      if previous,
        do: Application.put_env(:huismus, :password, previous),
        else: Application.delete_env(:huismus, :password)

      Auth.reset_rate_limit()
    end)

    :ok
  end

  test "allows open access when HUISMUS_PASSWORD is unset", %{conn: conn} do
    Application.delete_env(:huismus, :password)
    refute Auth.enabled?()

    {:ok, _view, _html} = live(conn, ~p"/")
    assert redirected_to(get(conn, ~p"/login")) == ~p"/"
  end

  test "redirects unauthenticated HTTP and LiveView requests to /login when enabled", %{
    conn: conn
  } do
    Application.put_env(:huismus, :password, "secret-pass")
    assert Auth.enabled?()

    conn = get(conn, ~p"/rules")
    assert redirected_to(conn) == ~p"/login"

    assert {:error, {:redirect, %{to: "/login"}}} = live(build_conn(), ~p"/")
  end

  test "blocks open redirects in sanitize_return_to" do
    assert Auth.sanitize_return_to("/rules") == "/rules"
    assert Auth.sanitize_return_to("/devices/abc?tab=1") == "/devices/abc?tab=1"
    assert Auth.sanitize_return_to("//evil.com") == "/"
    assert Auth.sanitize_return_to("https://evil.com") == "/"
    assert Auth.sanitize_return_to("/\\evil.com") == "/"
    assert Auth.sanitize_return_to(nil) == "/"
  end

  test "handles wrong password, login, return_to, password rotation, and logout", %{conn: conn} do
    Application.put_env(:huismus, :password, "secret-pass")

    # Wrong password returns 401.
    bad = post(conn, ~p"/login", session: %{password: "nope"})
    assert html_response(bad, 401) =~ "Wrong password."

    # Requesting /rules saves return_to, login redirects back to /rules.
    conn = get(conn, ~p"/rules")
    assert redirected_to(conn) == ~p"/login"

    authed = post(conn, ~p"/login", session: %{password: "secret-pass"})
    assert redirected_to(authed) == ~p"/rules"

    {:ok, view, _html} = live(authed, ~p"/")
    assert has_element?(view, "#sign-out")

    # Rotating the password immediately invalidates existing session cookies.
    Application.put_env(:huismus, :password, "rotated-pass")
    assert redirected_to(get(authed, ~p"/")) == ~p"/login"

    # Logout drops session cleanly.
    logged_out = delete(authed, ~p"/logout")
    assert redirected_to(logged_out) == ~p"/login"
  end

  test "rate-limits repeated failed login attempts per IP", %{conn: conn} do
    Application.put_env(:huismus, :password, "secret-pass")

    for _ <- 1..10 do
      resp = post(conn, ~p"/login", session: %{password: "wrong"})
      assert resp.status == 401
    end

    limited = post(conn, ~p"/login", session: %{password: "secret-pass"})
    assert limited.status == 429
  end
end
