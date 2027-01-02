defmodule HuismusWeb.AreaLive do
  @moduledoc "The form to rename or delete an area."
  use HuismusWeb, :live_view

  alias Huismus.Home

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case Enum.find(Home.areas(), &(to_string(&1.id) == id)) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("That area is gone."))
         |> push_navigate(to: ~p"/")}

      area ->
        form = to_form(%{"name" => area.name}, as: :area)
        {:ok, assign(socket, page_title: area.name, area: area, form: form)}
    end
  end

  # Also what puts the name back after a reconnect.
  @impl true
  def handle_event("change", %{"area" => params}, socket),
    do: {:noreply, assign(socket, form: to_form(params, as: :area))}

  def handle_event("save", %{"area" => %{"name" => name} = params}, socket) do
    case Home.rename_area(socket.assigns.area.id, name) do
      :ok ->
        {:noreply, push_navigate(socket, to: ~p"/#area-#{socket.assigns.area.id}")}

      {:error, :unknown_area} ->
        {:noreply, put_flash(socket, :error, gettext("That area is gone."))}

      {:error, %{errors: errors}} ->
        {:noreply, assign(socket, form: to_form(params, as: :area, errors: errors))}
    end
  end

  def handle_event("delete", _params, socket) do
    :ok = Home.delete_area(socket.assigns.area.id)
    {:noreply, push_navigate(socket, to: ~p"/")}
  end

  @impl true
  def handle_info(_event, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:devices} active_alarms={@active_alarms}>
      <.header>{@page_title}</.header>
      <.form for={@form} id="area-form" phx-change="change" phx-submit="save" class="space-y-2">
        <.input
          field={@form[:name]}
          label={gettext("Name")}
          maxlength="100"
          autocomplete="off"
          required
        />
        <div class="flex gap-2 pt-2">
          <.button variant="primary" phx-disable-with={gettext("Saving")}>{gettext("Save")}</.button>
          <.button navigate={~p"/#area-#{@area.id}"} class="btn btn-ghost">{gettext("Cancel")}</.button>
          <button
            type="button"
            id="delete-area"
            phx-click="delete"
            data-confirm={gettext("Delete this area? Its devices stay, without an area.")}
            class="btn btn-ghost ml-auto"
          >
            {gettext("Delete")}
          </button>
        </div>
      </.form>
    </Layouts.app>
    """
  end
end
