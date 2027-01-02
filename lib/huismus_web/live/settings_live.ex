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
  def handle_event("change", %{"settings" => params}, socket) do
    {:noreply,
     assign(socket,
       form: to_form(params, as: :settings),
       sun_times: preview_sun_times(params, socket.assigns.settings.time_zone)
     )}
  end

  def handle_event("pick_location", params, socket) do
    current_tz =
      socket.assigns.form.params["time_zone"] || socket.assigns.settings.time_zone

    tz =
      case params["time_zone"] do
        candidate when is_binary(candidate) ->
          if valid_time_zone?(String.trim(candidate)),
            do: String.trim(candidate),
            else: current_tz

        _ ->
          current_tz
      end

    lat = parse_coord(params["latitude"])
    lon = parse_coord(params["longitude"])

    form_params = %{
      "time_zone" => tz,
      "latitude" => format_coord(lat && Float.round(lat, 4)),
      "longitude" => format_coord(lon && Float.round(lon, 4))
    }

    {:noreply,
     assign(socket,
       form: to_form(form_params, as: :settings),
       sun_times: preview_sun_times(form_params, socket.assigns.settings.time_zone)
     )}
  end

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

  defp preview_sun_times(params, fallback_tz) do
    lat = parse_coord(params["latitude"])
    lon = parse_coord(params["longitude"])
    raw_tz = params["time_zone"]

    tz =
      if is_binary(raw_tz) and valid_time_zone?(String.trim(raw_tz)),
        do: String.trim(raw_tz),
        else: fallback_tz

    today_sun_times(%{latitude: lat, longitude: lon, time_zone: tz})
  end

  defp parse_coord(value) when is_number(value), do: value / 1

  defp parse_coord(value) when is_binary(value) do
    case Float.parse(String.trim(value)) do
      {num, ""} -> num
      _ -> nil
    end
  end

  defp parse_coord(_value), do: nil

  defp valid_time_zone?(""), do: false

  defp valid_time_zone?(tz) when is_binary(tz) do
    match?({:ok, _dt}, DateTime.shift_zone(~U[2026-01-01 00:00:00Z], tz))
  end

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

          <div
            id="place-search"
            phx-hook=".PlaceSearch"
            phx-update="ignore"
            class="relative"
          >
            <label for="location-search" class="mb-1 block text-xs font-medium text-base-content/70">
              {gettext("Find a place")}
            </label>
            <input
              id="location-search"
              type="search"
              role="combobox"
              aria-autocomplete="list"
              aria-expanded="false"
              aria-controls="location-suggestions"
              autocomplete="off"
              placeholder={gettext("Amsterdam")}
              class="input w-full"
            />
            <ul
              id="location-suggestions"
              role="listbox"
              hidden
              class="absolute z-20 mt-1 max-h-60 w-full overflow-y-auto rounded-box border border-base-300 bg-base-100 p-1 text-sm shadow-md"
            >
            </ul>
          </div>

          <.form
            for={@form}
            id="settings-form"
            phx-change="change"
            phx-submit="save"
            class="space-y-3"
          >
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

      <script :type={Phoenix.LiveView.ColocatedHook} name=".PlaceSearch">
        export default {
          mounted() {
            const input = this.el.querySelector("#location-search")
            const listbox = this.el.querySelector("#location-suggestions")
            let places = []
            let active = -1
            let typed = null
            let timer = null

            const labelFor = (item) => {
              const parts = [item.name, item.admin1, item.country]
                .filter((p) => typeof p === "string" && p.trim() !== "")
              return [...new Set(parts)].join(", ")
            }

            const move = (i) => {
              listbox.children[active]?.setAttribute("aria-selected", "false")
              listbox.children[active]?.classList.remove("bg-base-200")
              active = i
              const option = listbox.children[i]
              if (option) {
                option.setAttribute("aria-selected", "true")
                option.classList.add("bg-base-200")
                option.scrollIntoView({ block: "nearest" })
                input.setAttribute("aria-activedescendant", option.id)
              } else {
                input.removeAttribute("aria-activedescendant")
              }
            }

            const open = (on) => {
              listbox.hidden = !on
              input.setAttribute("aria-expanded", String(on))
              if (!on) move(-1)
            }

            const choose = (i) => {
              const item = places[i]
              if (!item) return
              clearTimeout(timer)
              typed?.abort()
              input.value = labelFor(item)
              open(false)
              this.pushEvent("pick_location", {
                latitude: item.latitude,
                longitude: item.longitude,
                time_zone: item.timezone || ""
              })
            }

            const suggest = async () => {
              typed?.abort()
              const query = input.value.trim()
              if (query.length < 2) {
                places = []
                listbox.replaceChildren()
                open(false)
                return
              }
              typed = new AbortController()
              const params = new URLSearchParams({ name: query, count: "5", format: "json" })
              try {
                const res = await fetch(
                  `https://geocoding-api.open-meteo.com/v1/search?${params}`,
                  { signal: typed.signal }
                )
                if (!res.ok) throw new Error(res.statusText)
                const data = await res.json()
                places = Array.isArray(data.results) ? data.results : []
              } catch (err) {
                if (err.name === "AbortError") return
                places = []
              }
              move(-1)
              listbox.replaceChildren(
                ...places.map((item, i) => {
                  const li = document.createElement("li")
                  li.role = "option"
                  li.id = `${listbox.id}-${i}`
                  li.textContent = labelFor(item)
                  li.setAttribute("aria-selected", "false")
                  li.className = "cursor-pointer rounded-field px-3 py-2 hover:bg-base-200"
                  li.addEventListener("click", () => choose(i))
                  return li
                })
              )
              open(places.length > 0)
            }

            input.addEventListener("input", () => {
              clearTimeout(timer)
              timer = setTimeout(suggest, 250)
            })

            input.addEventListener("keydown", (e) => {
              const n = places.length
              if (e.key === "ArrowDown" && n) {
                e.preventDefault()
                if (listbox.hidden) open(true)
                move((active + 1) % n)
              } else if (e.key === "ArrowUp" && n) {
                e.preventDefault()
                if (listbox.hidden) open(true)
                move(active > 0 ? active - 1 : n - 1)
              } else if (e.key === "Enter" && active >= 0) {
                e.preventDefault()
                choose(active)
              } else if (e.key === "Escape") {
                open(false)
              }
            })

            input.addEventListener("blur", () => open(false))
            listbox.addEventListener("mousedown", (e) => e.preventDefault())

            this.cleanup = () => {
              clearTimeout(timer)
              typed?.abort()
            }
          },
          destroyed() {
            this.cleanup?.()
          }
        }
      </script>
    </Layouts.app>
    """
  end
end
