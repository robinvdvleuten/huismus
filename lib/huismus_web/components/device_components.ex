defmodule HuismusWeb.DeviceComponents do
  @moduledoc "What the home page and the page of a device both show of a device."
  use HuismusWeb, :html

  import HuismusWeb.RuleComponents, only: [by_text: 3]

  alias Huismus.{Home, Rules}
  alias HuismusWeb.{Attention, Capability, Clock, ControlComponent}

  attr :device, :map,
    required: true,
    doc: "one of `Huismus.Home.devices/0` that cannot be reached"

  # What it had is not what it has, but better than nothing.
  def lost(assigns) do
    ~H"""
    <p class="flex items-center gap-2">
      <.icon name="hero-exclamation-triangle-mini" class="size-4 flex-none text-warning" />
      {if @device.status == :missing, do: gettext("Missing"), else: gettext("Cannot be reached")}
    </p>
    <p id={"#{@device.id}-last"} class="text-base-content/70">{last_text(@device)}</p>
    """
  end

  defp last_text(device) do
    texts =
      for %{kind: kind, state: %{value: value}} = capability <- device.capabilities,
          value != nil and Attention.important?(capability),
          do: Capability.text(kind, value)

    if texts == [] do
      gettext("Unknown now.")
    else
      gettext("Unknown now. %{values} at %{time}.",
        values: Enum.join(texts, " · "),
        time: Clock.local(Attention.last_heard(device))
      )
    end
  end

  attr :device, :map, required: true
  attr :wanted, :map, required: true, doc: "the `devices` of what the rules remember"
  attr :rules, :map, required: true, doc: "from `HuismusWeb.RuleComponents.index/1`"

  @doc "A slider for everything of the device that can be set with one."
  def controls(assigns) do
    ~H"""
    <.live_component
      :for={capability <- Enum.filter(@device.capabilities, &control?/1)}
      module={ControlComponent}
      id={"#{@device.id}-#{capability.key}"}
      device={@device}
      capability={capability}
      by={decided_text(@device, @wanted[@device.id], capability.key, @rules)}
    />
    """
  end

  @doc "Whether `controls/1` shows the capability, with its value."
  def control?(capability), do: capability.kind.ui == :slider and capability.kind.settable

  # Who gave the device what it has.
  defp decided_text(device, %{by: by, set: set, done: done}, key, rules)
       when is_map_key(set, key) do
    known? = Enum.any?(device.capabilities, &(&1.key == key and &1.state.value != nil))

    if Home.reachable?(device) and done and known? and not Rules.has?(device, set),
      do: gettext("changed by hand or another app"),
      else: by_text(by, nil, rules)
  end

  defp decided_text(_device, _wanted, _key, _rules), do: nil
end
