defmodule HuismusWeb.DeviceLive do
  @moduledoc "The form to give a device a name and an area."
  use HuismusWeb, :live_view

  alias Huismus.Home
  alias HuismusWeb.Capability

  # The option of the select that shows the field for a new area.
  @new "new"

  @impl true
  def mount(%{"id" => id}, _session, socket) do
    case Enum.find(Home.devices(), &(&1.id == id)) do
      nil ->
        {:ok,
         socket
         |> put_flash(:error, gettext("That device is gone."))
         |> push_navigate(to: ~p"/")}

      device ->
        params = %{"name" => device.own_name, "area_id" => device.area && device.area.id}
        title = Capability.device_name(device)
        form = device_form(params)
        {:ok, assign(socket, page_title: title, device: device, areas: Home.areas(), form: form)}
    end
  end

  defp device_form(params, errors \\ []), do: to_form(params, as: :device, errors: errors)

  @impl true
  def handle_event("change", %{"device" => params}, socket),
    do: {:noreply, assign(socket, form: device_form(params))}

  def handle_event("save", %{"device" => params}, socket) do
    with {:ok, area_id} <- area_id(params),
         attrs = %{"name" => params["name"], "area_id" => area_id},
         :ok <- Home.describe(socket.assigns.device.id, attrs) do
      {:noreply, push_navigate(socket, to: ~p"/#device-#{socket.assigns.device.id}")}
    else
      {:error, :unknown_device} ->
        {:noreply, put_flash(socket, :error, gettext("That device is gone."))}

      {:error, %{data: %Home.Area{}, errors: [name: error]}} ->
        {:noreply, assign(socket, form: device_form(params, new_area: error))}

      {:error, %{errors: errors}} ->
        {:noreply, assign(socket, areas: Home.areas(), form: device_form(params, errors))}
    end
  end

  defp area_id(%{"area_id" => @new} = params),
    do: with({:ok, area} <- Home.add_area(params["new_area"]), do: {:ok, area.id})

  defp area_id(params), do: {:ok, params["area_id"]}

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:devices}>
      <.header>
        {gettext("Change device")}
        <:subtitle>{@device.announced_name}</:subtitle>
      </.header>
      <.form for={@form} id="device-form" phx-change="change" phx-submit="save" class="space-y-2">
        <.input
          field={@form[:name]}
          label={gettext("Name")}
          placeholder={@device.announced_name}
          maxlength="100"
          autocomplete="off"
        />
        <.input
          field={@form[:area_id]}
          type="select"
          label={gettext("Area")}
          prompt={gettext("No area")}
          options={Enum.map(@areas, &{&1.name, &1.id}) ++ [{gettext("New area…"), new()}]}
        />
        <.input
          :if={@form[:area_id].value == new()}
          field={@form[:new_area]}
          label={gettext("Name of the new area")}
          maxlength="100"
          autocomplete="off"
          phx-mounted={JS.focus()}
          required
        />
        <div class="flex gap-2 pt-2">
          <.button variant="primary" phx-disable-with={gettext("Saving")}>{gettext("Save")}</.button>
          <.button navigate={~p"/#device-#{@device.id}"} class="btn btn-ghost">{gettext("Cancel")}</.button>
        </div>
      </.form>
    </Layouts.app>
    """
  end

  defp new, do: @new
end
