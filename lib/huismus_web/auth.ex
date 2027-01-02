defmodule HuismusWeb.Auth do
  @moduledoc """
  Optional household password authentication configured via `HUISMUS_PASSWORD`.

  Stores a SHA-256 derived token in the signed session cookie (no database
  tables required). Rotating `HUISMUS_PASSWORD` invalidates all existing
  sessions immediately. Includes an in-memory per-IP brute-force rate limiter.
  """

  import Plug.Conn
  import Phoenix.Controller, only: [redirect: 2]

  @attempts_table :huismus_auth_attempts
  @max_failures 10
  @window_ms 5 * 60 * 1_000

  @doc "Ensures the ETS table for login rate limiting exists."
  def ensure_table do
    if :ets.whereis(@attempts_table) == :undefined do
      :ets.new(@attempts_table, [:named_table, :public, read_concurrency: true])
    end

    :ok
  end

  @doc "Whether password authentication is enabled."
  def enabled?, do: password() not in [nil, ""]

  @doc "Checks `given` against the configured password in constant time."
  def valid_password?(given) when is_binary(given) do
    case password() do
      expected when is_binary(expected) and expected != "" ->
        :crypto.hash_equals(sha256(given), sha256(expected))

      _ ->
        false
    end
  end

  def valid_password?(_given), do: false

  @doc "The session token derived from the current password."
  def session_token do
    case password() do
      expected when is_binary(expected) and expected != "" ->
        "huismus-session:#{expected}" |> sha256() |> Base.encode64()

      _ ->
        nil
    end
  end

  @doc "Whether `session` is authenticated (always true when auth is disabled)."
  def authenticated?(session) when is_map(session) do
    if enabled?() do
      given = session["auth_token"]
      expected = session_token()

      is_binary(given) and is_binary(expected) and
        :crypto.hash_equals(sha256(given), sha256(expected))
    else
      true
    end
  end

  @doc "Sanitizes a post-login redirect target, blocking open redirects."
  def sanitize_return_to(path) when is_binary(path) do
    cond do
      not String.starts_with?(path, "/") -> "/"
      String.starts_with?(path, "//") -> "/"
      String.contains?(path, "\\") -> "/"
      String.match?(path, ~r/[\x00-\x1F\x7F]/) -> "/"
      true -> path
    end
  end

  def sanitize_return_to(_path), do: "/"

  @doc "Checks whether `ip` is currently rate-limited from too many failed logins."
  def check_rate_limit(ip) do
    ensure_table()
    recent = recent_failures(ip)
    if length(recent) >= @max_failures, do: {:error, :rate_limited}, else: :ok
  end

  @doc "Records a failed login attempt for `ip`."
  def record_failure(ip) do
    ensure_table()
    now = System.monotonic_time(:millisecond)
    recent = [now | recent_failures(ip)] |> Enum.take(@max_failures)
    :ets.insert(@attempts_table, {ip, recent})
    :ok
  end

  @doc "Clears recorded login failures for `ip`."
  def clear_failures(ip) do
    ensure_table()
    :ets.delete(@attempts_table, ip)
    :ok
  end

  @doc "Clears all rate-limit entries (used in tests)."
  def reset_rate_limit do
    ensure_table()
    :ets.delete_all_objects(@attempts_table)
    :ok
  end

  @doc "Plug requiring authentication for browser routes when enabled."
  def require_auth(conn, _opts) do
    if authenticated?(get_session(conn)) do
      conn
    else
      return_to = current_path(conn) |> sanitize_return_to()

      conn
      |> put_session(:return_to, return_to)
      |> redirect(to: "/login")
      |> halt()
    end
  end

  @doc "LiveView `on_mount` hook enforcing authentication when enabled."
  def on_mount(:require_auth, _params, session, socket) do
    if authenticated?(session) do
      {:cont, socket}
    else
      {:halt, Phoenix.LiveView.redirect(socket, to: "/login")}
    end
  end

  defp current_path(%Plug.Conn{request_path: path, query_string: ""}), do: path
  defp current_path(%Plug.Conn{request_path: path, query_string: query}), do: "#{path}?#{query}"

  defp recent_failures(ip) do
    cutoff = System.monotonic_time(:millisecond) - @window_ms

    case :ets.lookup(@attempts_table, ip) do
      [{^ip, timestamps}] -> Enum.filter(timestamps, &(&1 > cutoff))
      [] -> []
    end
  end

  defp password, do: Application.get_env(:huismus, :password)
  defp sha256(value), do: :crypto.hash(:sha256, value)
end
