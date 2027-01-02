defmodule HuismusWeb.SessionHTML do
  use HuismusWeb, :html

  def new(assigns) do
    ~H"""
    <Layouts.auth flash={@flash}>
      <div class="space-y-4">
        <h1 class="text-lg font-semibold">{gettext("Sign in to Huismus")}</h1>
        <.form for={@form} id="login-form" action={~p"/login"} class="space-y-4">
          <.input
            field={@form[:password]}
            type="password"
            label={gettext("Password")}
            autocomplete="current-password"
            autofocus
            required
          />
          <.button variant="primary" class="btn btn-primary w-full">
            {gettext("Sign in")}
          </.button>
        </.form>
      </div>
    </Layouts.auth>
    """
  end
end
