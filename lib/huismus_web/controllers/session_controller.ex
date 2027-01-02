defmodule HuismusWeb.SessionController do
  use HuismusWeb, :controller

  alias HuismusWeb.Auth

  def new(conn, _params) do
    if Auth.authenticated?(get_session(conn)) do
      redirect(conn, to: ~p"/")
    else
      render(conn, :new, form: Phoenix.Component.to_form(%{"password" => ""}, as: :session))
    end
  end

  def create(conn, %{"session" => %{"password" => password}}) do
    ip = conn.remote_ip
    form = Phoenix.Component.to_form(%{"password" => ""}, as: :session)

    case Auth.check_rate_limit(ip) do
      {:error, :rate_limited} ->
        conn
        |> put_status(:too_many_requests)
        |> put_flash(:error, gettext("Too many failed attempts. Please try again later."))
        |> render(:new, form: form)

      :ok ->
        if Auth.valid_password?(password) do
          Auth.clear_failures(ip)
          return_to = conn |> get_session(:return_to) |> Auth.sanitize_return_to()

          conn
          |> configure_session(renew: true)
          |> delete_session(:return_to)
          |> put_session(:auth_token, Auth.session_token())
          |> redirect(to: return_to)
        else
          Auth.record_failure(ip)

          conn
          |> put_status(:unauthorized)
          |> put_flash(:error, gettext("Wrong password."))
          |> render(:new, form: form)
        end
    end
  end

  def delete(conn, _params) do
    target = if Auth.enabled?(), do: ~p"/login", else: ~p"/"

    conn
    |> configure_session(drop: true)
    |> redirect(to: target)
  end
end
