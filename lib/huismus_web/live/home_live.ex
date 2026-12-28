defmodule HuismusWeb.HomeLive do
  @moduledoc """
  Shows what needs attention, and then every device by area, with a control
  for each capability that can be set.
  """
  use HuismusWeb, :live_view

  import HuismusWeb.DeviceComponents
  import HuismusWeb.RuleComponents, only: [index: 1]

  alias Huismus.{Home, Rules}
  alias Huismus.Rules.Rule
  alias HuismusWeb.{Attention, Capability}

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket) do
      Home.subscribe()
      Rules.subscribe()
    end

    {:ok, socket |> assign(page_title: gettext("Devices")) |> load()}
  end

  @impl true
  def handle_info(:rules_changed, socket), do: {:noreply, load(socket, Rules.list())}
  def handle_info(_event, socket), do: {:noreply, load(socket, Rules.live_list())}

  # In each area the hubs come first, then the devices behind them.
  defp load(socket, saved \\ Rules.live_list()) do
    all = Home.devices()

    needed =
      for {_id, rule} <- Rules.running(saved),
          line <- rule.lines,
          of <- Rule.reads(line.if),
          do: of

    devices =
      all
      |> Enum.sort_by(&{&1.via != nil, &1.name, &1.id})
      |> Enum.group_by(&(&1.area && &1.area.id))

    groups = for area <- Home.areas(), do: {area, devices[area.id] || []}
    groups = if devices[nil], do: groups ++ [{nil, devices[nil]}], else: groups

    assign(socket,
      groups: groups,
      attention: Attention.list(all, needed),
      rules: index(saved),
      wanted: Rules.live_memory().devices
    )
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} page={:devices} wide>
      <h1 class="text-lg font-semibold">{@page_title}</h1>
      <p :if={@groups == []} class="text-sm text-base-content/70">
        {gettext("No devices yet.")}
        <.link navigate={~p"/integrations"} class="link">{gettext("Add one under Integrations.")}</.link>
      </p>
      <section :if={@attention != []} id="attention" class="space-y-2" aria-live="polite">
        <h2 class="font-semibold">{gettext("Needs attention")}</h2>
        <ul class="grid gap-2 md:grid-cols-2">
          <li :for={item <- @attention} id={"attention-#{item.device.id}"}>
            <.link
              navigate={~p"/devices/#{item.device.id}"}
              class={[
                "flex items-center gap-3 rounded-box border p-3 text-sm",
                if(item.level == :alarm,
                  do: "border-error bg-error text-error-content",
                  else: "border-warning"
                )
              ]}
            >
              <.icon
                name={
                  if item.level == :alarm, do: "hero-bell-alert", else: "hero-exclamation-triangle"
                }
                class={["size-5 flex-none", item.level == :trouble && "text-warning"]}
              />
              <span class="flex-1">
                <span class="block font-medium">{Capability.place_name(item.device)}</span>
                <span :for={text <- item.texts} class="block">{text}</span>
              </span>
              <.icon name="hero-chevron-right-mini" class="size-5 flex-none opacity-70" />
            </.link>
          </li>
        </ul>
      </section>
      <div class="gap-6 space-y-6 md:columns-2 xl:columns-3">
        <section
          :for={{area, devices} <- @groups}
          id={"area-#{if area, do: area.id, else: "none"}"}
          class="scroll-mt-4 break-inside-avoid space-y-2"
        >
          <h2 class="font-semibold">
            <.link :if={area} navigate={~p"/areas/#{area.id}"} class="flex items-center gap-1 py-1">
              {area.name} <.icon name="hero-chevron-right-mini" class="size-5 opacity-70" />
            </.link>
            <span :if={!area}>{heading(@groups)}</span>
          </h2>
          <p :if={devices == []} class="text-sm text-base-content/70">
            {gettext("No devices here.")}
          </p>
          <ul :if={devices != []} class="divide-y divide-base-300 rounded-box border border-base-300">
            <li
              :for={device <- devices}
              id={"device-#{device.id}"}
              class="scroll-mt-4 space-y-1 p-3 text-sm"
            >
              <.link
                navigate={~p"/devices/#{device.id}"}
                class="flex items-center justify-between gap-2 text-base font-medium"
              >
                {Capability.device_name(device)}
                <.icon name="hero-chevron-right-mini" class="size-5 flex-none opacity-70" />
              </.link>
              <.lost :if={!Home.reachable?(device)} device={device} />
              <p :if={Home.reachable?(device)} class="text-base-content/70">
                <span
                  :for={{capability, index} <- Enum.with_index(measured(device))}
                  id={"#{device.id}-#{capability.key}"}
                  class={Attention.alarm?(capability) && "font-semibold text-base-content"}
                >
                  <span :if={index > 0} aria-hidden="true">·</span>
                  <.icon
                    :if={Attention.alarm?(capability)}
                    name="hero-bell-alert-mini"
                    class="size-4 text-error"
                  />
                  {Capability.text(capability.kind, capability.state.value)}
                </span>
                <span :if={Enum.filter(device.capabilities, &Attention.important?/1) == []}>
                  {gettext("Connected")}
                </span>
              </p>
              <.controls device={device} wanted={@wanted} rules={@rules} />
            </li>
          </ul>
        </section>
      </div>
    </Layouts.app>
    """
  end

  defp heading([_only]), do: gettext("Devices")
  defp heading(_groups), do: gettext("No area")

  defp measured(device),
    do: Enum.filter(device.capabilities, &(Attention.important?(&1) and not control?(&1)))
end
