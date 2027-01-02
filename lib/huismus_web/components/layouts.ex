defmodule HuismusWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use HuismusWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash} page={:devices}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :page, :atom,
    required: true,
    values: [:devices, :rules, :integrations, :settings],
    doc: "where in the menu this page is"

  attr :wide, :boolean, default: false, doc: "whether the page has columns"

  attr :active_alarms, :list,
    default: [],
    doc: "active safety alarms shown in a banner below the header"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <header class="navbar flex-wrap gap-x-4 px-4 sm:px-6 lg:px-8">
      <div class="hidden flex-1 sm:block">
        <.link navigate={~p"/"} class="text-sm font-semibold">Huismus</.link>
      </div>
      <nav class="flex flex-none items-center gap-6 text-sm">
        <.link
          :for={
            {page, path, name} <- [
              {:devices, ~p"/", gettext("Devices")},
              {:rules, ~p"/rules", gettext("Rules")},
              {:integrations, ~p"/integrations", gettext("Integrations")},
              {:settings, ~p"/settings", gettext("Settings")}
            ]
          }
          navigate={path}
          aria-current={page == @page && "page"}
          class="border-b-2 border-transparent py-3 aria-[current=page]:border-current aria-[current=page]:font-semibold"
        >
          {name}
        </.link>
        <.link
          :if={HuismusWeb.Auth.enabled?()}
          href={~p"/logout"}
          method="delete"
          id="sign-out"
          class="border-b-2 border-transparent py-3 text-base-content/70 hover:text-base-content"
        >
          {gettext("Sign out")}
        </.link>
      </nav>
    </header>

    <section
      :if={@active_alarms != []}
      id="global-alarms"
      role="alert"
      aria-live="assertive"
      class="px-4 pt-2 sm:px-6 lg:px-8"
    >
      <ul class="mx-auto max-w-6xl space-y-2">
        <li :for={item <- @active_alarms} id={"global-alarm-#{item.device.id}"}>
          <.link
            navigate={~p"/devices/#{item.device.id}"}
            class="flex items-center gap-3 rounded-box border border-error bg-error p-3 text-sm text-error-content"
          >
            <.icon name="hero-bell-alert" class="size-5 flex-none" />
            <span class="flex-1">
              <span class="font-semibold">{HuismusWeb.Capability.place_name(item.device)}</span>
              <span class="opacity-90">· {Enum.join(item.texts, " · ")}</span>
            </span>
            <.icon name="hero-chevron-right-mini" class="size-5 flex-none opacity-80" />
          </.link>
        </li>
      </ul>
    </section>

    <main class="px-4 py-6 sm:px-6 lg:px-8">
      <div class={["mx-auto space-y-6", if(@wide, do: "max-w-6xl", else: "max-w-2xl")]}>
        {render_slot(@inner_block)}
      </div>
    </main>

    <footer class="flex justify-center px-4 py-6">
      <.theme_toggle />
    </footer>

    <.flash_group flash={@flash} />
    """
  end

  @doc "Minimal centered layout for the login page."
  attr :flash, :map, required: true
  slot :inner_block, required: true

  def auth(assigns) do
    ~H"""
    <main class="flex min-h-screen flex-col items-center justify-center px-4 py-12">
      <div class="w-full max-w-sm rounded-box border border-base-300 bg-base-100 p-6 shadow-sm">
        {render_slot(@inner_block)}
      </div>
      <div class="mt-8">
        <.theme_toggle />
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 [[data-theme-source=system]_&]:!left-0 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
        aria-label={gettext("Colors of the system")}
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
        aria-label={gettext("Light")}
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
        aria-label={gettext("Dark")}
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end
end
