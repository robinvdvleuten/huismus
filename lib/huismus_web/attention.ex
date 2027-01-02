defmodule HuismusWeb.Attention do
  @moduledoc """
  Which devices need someone to look at them, and why. It only knows what
  devices report: one that went silent without its hub saying so is not here.
  """
  use Gettext, backend: HuismusWeb.Gettext

  alias Huismus.Home
  alias HuismusWeb.{Capability, Clock}

  # shortcut: a guess for every battery; let a kind say it once one is too late.
  @low_battery 0.15

  @doc """
  The `devices` of `Huismus.Home.devices/0` that need attention, those with an
  alarm first, each with its `level`, `:alarm` or `:trouble`, and `texts`.
  `needed` are the `{device_id, key}` that rules look at.

  Of what cannot be reached because its hub cannot, only the hub is here.
  """
  def list(devices, needed) do
    lost = for device <- devices, not Home.reachable?(device), do: {device.entry, device.uid}

    items = for device <- devices, item = item(device, lost, needed), item.texts != [], do: item

    Enum.sort_by(items, &{&1.level, Capability.place_name(&1.device)})
  end

  @doc "Active safety alarms (such as smoke or water leak) across `devices`."
  def active_alarms(devices) do
    devices |> list([]) |> Enum.filter(&(&1.level == :alarm))
  end

  defp item(device, lost, needed) do
    alarms = Enum.filter(device.capabilities, &alarm?/1)
    behind? = {device.entry, device.via} in lost

    %{
      device: device,
      level: if(alarms == [], do: :trouble, else: :alarm),
      texts: texts(device, alarms, behind?, needed)
    }
  end

  @doc "Whether a capability of `Huismus.Home.devices/0` is an alarm that is on."
  def alarm?(capability),
    do: capability.kind.ui == :alarm and important?(capability) and capability.state.value == true

  @doc "Whether a capability is about what the device is for, and not about the device itself."
  def important?(capability), do: capability.kind.category == :default

  defp texts(device, alarms, behind?, needed) do
    alarm_texts = for alarm <- alarms, do: Capability.capability_text(alarm, true)
    hidden? = Map.get(device, :hidden, false)

    cond do
      hidden? -> alarm_texts
      Home.reachable?(device) -> alarm_texts ++ troubles(device, needed)
      behind? and alarms == [] -> []
      true -> alarm_texts ++ [lost_text(device)] ++ low_battery(device)
    end
  end

  defp lost_text(%{status: :missing}), do: gettext("Missing: its hub no longer has it.")

  defp lost_text(device) do
    if at = last_heard(device),
      do: gettext("Cannot be reached. Last heard at %{time}.", time: Clock.local(at)),
      else: gettext("Cannot be reached.")
  end

  def last_heard(device) do
    device.capabilities
    |> Enum.map(& &1.state.last_reported)
    |> Enum.reject(&is_nil/1)
    |> Enum.max(DateTime, fn -> nil end)
  end

  defp troubles(device, needed) do
    broken =
      for %{kind: %{ui: :alarm}, state: %{value: true}} = capability <- device.capabilities,
          not important?(capability) and not Map.get(capability, :hidden, false),
          do: Capability.capability_text(capability, true)

    broken ++ low_battery(device) ++ unknowns(device, needed)
  end

  defp low_battery(device) do
    for %{kind: %{id: "battery"}, state: %{value: value}} = capability <- device.capabilities,
        value != nil and value <= @low_battery and not Map.get(capability, :hidden, false),
        do: Capability.capability_text(capability, value)
  end

  defp unknowns(device, needed) do
    for %{kind: kind, state: %{value: nil}} = capability <- device.capabilities do
      cond do
        {device.id, capability.key} in needed ->
          gettext("%{what}, and a rule needs it",
            what: Capability.capability_text(capability, nil)
          )

        kind.ui == :alarm and important?(capability) and not Map.get(capability, :hidden, false) ->
          Capability.capability_text(capability, nil)

        true ->
          nil
      end
    end
    |> Enum.reject(&is_nil/1)
  end
end
