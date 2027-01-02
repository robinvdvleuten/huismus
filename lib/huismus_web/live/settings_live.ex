defmodule HuismusWeb.SettingsLive do
  @moduledoc """
  Household-wide settings stored in SQLite (`time_zone` and coordinates for
  sunrise/sunset rules), with environment variables acting as fallback defaults.
  """
  use HuismusWeb, :live_view

  alias Huismus.{Clock, Settings, Sun}
  alias HuismusWeb.Clock, as: WebClock

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Settings.subscribe()

    {:ok,
     socket
     |> assign(page_title: gettext("Settings"))
     |> load_settings()}
  end

  @impl true
  def handle_event("save", %{"settings" => params}, socket) do
    case Settings.save(params) do
      {:ok, _settings} ->
        {:noreply,
         socket
         |> load_settings()
         |> put_flash(:info, gettext("Settings saved."))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, form: to_form(changeset, as: :settings))}
    end
  end

  def handle_event("reset", _params, socket) do
    {:ok, _settings} = Settings.reset()

    {:noreply,
     socket
     |> load_settings()
     |> put_flash(:info, gettext("Reset to defaults."))}
  end

  @impl true
  def handle_info(:settings_changed, socket), do: {:noreply, load_settings(socket)}

  defp load_settings(socket) do
    settings = Settings.get()
    sun_times = today_sun_times(settings)

    assign(socket,
      settings: settings,
      sun_times: sun_times,
      form:
        to_form(
          %{
            "time_zone" => settings.time_zone,
            "latitude" => format_coord(settings.latitude),
            "longitude" => format_coord(settings.longitude)
          },
          as: :settings
        )
    )
  end

  defp today_sun_times(%{latitude: lat, longitude: lon, time_zone: tz})
       when is_number(lat) and is_number(lon) do
    date = Clock.local_date(DateTime.utc_now(), tz)
    Sun.times(date, lat, lon, tz)
  end

  defp today_sun_times(_settings), do: nil

  defp format_coord(nil), do: ""
  defp format_coord(num) when is_number(num), do: to_string(num)

  defp source_label(:db), do: gettext("Saved in Huismus")
  defp source_label(:env), do: gettext("Environment variables")
  defp source_label(:default), do: gettext("Default")

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:settings} active_alarms={@active_alarms}>
      <.header>{@page_title}</.header>

      <div class="space-y-6 pb-8">
        <section
          id="location-settings-section"
          class="space-y-4 rounded-box border border-base-300 p-4"
        >
          <div class="flex flex-wrap items-center justify-between gap-2">
            <h2 class="font-semibold">{gettext("Time zone and location")}</h2>
            <span id="settings-source" class="text-xs text-base-content/60">
              {source_label(@settings.source)}
            </span>
          </div>

          <.form for={@form} id="settings-form" phx-submit="save" class="space-y-3">
            <.input
              field={@form[:time_zone]}
              id="settings-time-zone"
              type="text"
              label={gettext("Time zone")}
              placeholder="Europe/Amsterdam"
              autocomplete="off"
            />
            <div class="grid gap-3 sm:grid-cols-2">
              <.input
                field={@form[:latitude]}
                id="settings-latitude"
                type="number"
                step="any"
                min="-90"
                max="90"
                label={gettext("Latitude")}
                placeholder="52.3676"
              />
              <.input
                field={@form[:longitude]}
                id="settings-longitude"
                type="number"
                step="any"
                min="-180"
                max="180"
                label={gettext("Longitude")}
                placeholder="4.9041"
              />
            </div>

            <p
              :if={@sun_times}
              id="sun-times-preview"
              class="text-xs text-base-content/70 tabular-nums"
            >
              {gettext("Today: sunrise %{sunrise} · sunset %{sunset}",
                sunrise:
                  if(@sun_times.sunrise,
                    do: WebClock.format_time(@sun_times.sunrise),
                    else: gettext("—")
                  ),
                sunset:
                  if(@sun_times.sunset,
                    do: WebClock.format_time(@sun_times.sunset),
                    else: gettext("—")
                  )
              )}
            </p>

            <div class="flex flex-wrap items-center gap-2 pt-1">
              <.button id="save-settings" variant="primary" phx-disable-with={gettext("Saving…")}>
                {gettext("Save")}
              </.button>
              <button
                :if={@settings.has_db?}
                id="reset-settings"
                type="button"
                class="btn btn-ghost"
                phx-click="reset"
              >
                {gettext("Reset to defaults")}
              </button>
            </div>
          </.form>
        </section>

        <section
          id="backup-section"
          class="space-y-3 rounded-box border border-base-300 p-4"
        >
          <h2 class="font-semibold">{gettext("Backup")}</h2>
          <p class="text-sm text-base-content/70">
            {gettext(
              "Download a consistent copy of Huismus's SQLite database (Matter fabric and bridge keys, device names and areas, rules, integration settings, and sensor history). Keep it private."
            )}
          </p>
          <form id="backup-form" action={~p"/settings/backup"} method="post">
            <input type="hidden" name="_csrf_token" value={Plug.CSRFProtection.get_csrf_token()} />
            <.button id="download-backup" variant="primary">
              {gettext("Download backup")}
            </.button>
          </form>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
