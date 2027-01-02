defmodule HuismusWeb.Capability do
  @moduledoc """
  Capabilities and their values as text, in the unit people use: a ratio is
  stored as 0.7 and shown and typed as 70 %.
  """
  use Gettext, backend: HuismusWeb.Gettext

  @doc """
  Every capability of `devices` by `{device_id, key}`, with the name of its
  `device` and area, its `kind`, `value` and `name`. Two of one device that share
  a name, such as the fan speed that is set and the one that is measured, get
  their unit. The `option` is its name within its `area`, and has the area only
  when another device has the same name.
  """
  def index(devices) do
    names = Enum.frequencies_by(devices, &device_name/1)

    for device <- devices, capability <- device.capabilities, into: %{} do
      base_name = label(capability)
      same = Enum.count(device.capabilities, &(label(&1) == base_name))
      unit = unit(capability.kind)
      name = if same > 1 and unit, do: "#{base_name} (#{unit})", else: base_name
      alone? = names[device_name(device)] == 1

      {{device.id, capability.key},
       %{
         device: place_name(device),
         kind: capability.kind,
         value: capability.state.value,
         name: name,
         area: device.area && device.area.name,
         option: "#{if alone?, do: device_name(device), else: place_name(device)} · #{name}"
       }}
    end
  end

  def device_name(device), do: device.name || gettext("Unnamed device")

  @doc "The name of a device with its area, for where the area is not shown already."
  def place_name(%{area: nil} = device), do: device_name(device)
  def place_name(%{area: area} = device), do: "#{area.name} · #{device_name(device)}"

  @doc "The name of a capability of `index/1` with its device."
  def full_name(capability), do: "#{capability.device} · #{capability.name}"

  def name(kind), do: Gettext.gettext(HuismusWeb.Gettext, kind.name)

  @doc "The user's custom name for a capability, its announced name, or its kind's translated name."
  def label(%{own_name: own_name}) when is_binary(own_name) and own_name != "", do: own_name

  def label(%{announced_name: announced_name})
      when is_binary(announced_name) and announced_name != "",
      do: announced_name

  def label(%{kind: kind}), do: name(kind)

  @doc """
  Formats a capability and its value, preferring the user's custom capability
  name (or the integration's announced name) when one is set.
  """
  def capability_text(capability, value, show \\ &format/2)

  def capability_text(%{kind: kind} = capability, value, show) do
    custom_name =
      non_empty(Map.get(capability, :own_name)) || non_empty(Map.get(capability, :announced_name))

    case {custom_name, value} do
      {nil, _} ->
        text(kind, value, show)

      {name, nil} ->
        gettext("%{name} unknown", name: name)

      {name, value} ->
        cond do
          kind.type == :boolean -> "#{name} #{words(kind, value)}"
          kind.type in [:enum, :event] -> "#{name} #{value_label(kind, value)}"
          true -> "#{name} #{show.(kind, value)}"
        end
    end
  end

  defp non_empty(str) when is_binary(str) and str != "", do: str
  defp non_empty(_other), do: nil

  @doc """
  A capability and its value in words, as it stands on its own: "Humidity
  55.1 %", "No smoke" or "45 % open". `show` is how to write a number:
  `format/2` for what is measured, `exact/2` for what someone chose.
  """
  def text(kind, value, show \\ &format/2)

  def text(%{id: "position"}, nil, _show), do: gettext("Position unknown")

  def text(%{id: "position"} = kind, value, show) do
    case round(value * 100) do
      0 -> gettext("Closed")
      100 -> gettext("Open")
      _ -> gettext("%{value} open", value: show.(kind, value))
    end
  end

  def text(kind, nil, _show), do: gettext("%{name} unknown", name: name(kind))
  def text(%{yes: yes}, true, _show) when yes != nil, do: Gettext.gettext(HuismusWeb.Gettext, yes)
  def text(%{no: no}, false, _show) when no != nil, do: Gettext.gettext(HuismusWeb.Gettext, no)

  def text(%{type: type} = kind, value, _show) when type in [:enum, :event],
    do: "#{name(kind)} #{value_label(kind, value)}"

  def text(kind, value, show), do: "#{name(kind)} #{show.(kind, value)}"

  @doc "A value in words, for next to the name of its capability: \"No smoke\", \"55.1 %\"."
  def words(%{type: type, id: id} = kind, value)
      when value != nil and (type == :boolean or id == "position"),
      do: text(kind, value)

  def words(%{type: type} = kind, value) when value != nil and type in [:enum, :event],
    do: value_label(kind, value)

  def words(kind, value), do: format(kind, value)

  @doc "A value as it is measured, with the decimals of its kind."
  def format(_kind, nil), do: gettext("unknown")
  def format(%{type: :boolean}, true), do: gettext("yes")
  def format(%{type: :boolean}, false), do: gettext("no")

  def format(%{type: type} = kind, value) when type in [:enum, :event],
    do: value_label(kind, value)

  def format(%{type: :number} = kind, value),
    do: value |> shown(kind) |> decimals(kind.decimals) |> with_unit(kind)

  def format(_kind, value), do: to_string(value)

  @doc "A value as someone chose it: 70 %, not 70.0 %."
  def exact(%{type: :number} = kind, value), do: kind |> to_input(value) |> with_unit(kind)
  def exact(kind, value), do: format(kind, value)

  @doc "A value for an input, without its unit."
  def to_input(_kind, nil), do: nil

  def to_input(%{type: :number} = kind, value) do
    (shown(value, kind) / 1)
    |> :erlang.float_to_binary([{:decimals, 4}, :compact])
    |> String.replace_suffix(".0", "")
  end

  def to_input(_kind, value), do: to_string(value)

  @doc "Reads what was typed or chosen in an input."
  def from_input(%{type: :number} = kind, text) do
    case Float.parse(text) do
      {number, ""} -> {:ok, stored(number, kind)}
      _ -> :error
    end
  end

  def from_input(%{type: :boolean}, "true"), do: {:ok, true}
  def from_input(%{type: :boolean}, "false"), do: {:ok, false}

  def from_input(%{type: :enum, values: values}, text),
    do: if(text in values, do: {:ok, text}, else: :error)

  def from_input(_kind, _text), do: :error

  def unit(%{unit: :ratio}), do: "%"
  def unit(%{unit: :celsius}), do: "°C"
  def unit(%{unit: :rpm}), do: "rpm"
  def unit(%{unit: :kelvin}), do: "K"
  def unit(%{unit: :lux}), do: "lx"
  def unit(%{unit: :watt}), do: "W"
  def unit(%{unit: :kwh}), do: "kWh"
  def unit(%{unit: :m3}), do: "m³"
  def unit(_kind), do: nil

  defp value_label(%{id: "thermostat_mode"}, "off"), do: gettext("Off")
  defp value_label(%{id: "thermostat_mode"}, "heat"), do: gettext("Heat")
  defp value_label(%{id: "thermostat_mode"}, "cool"), do: gettext("Cool")
  defp value_label(%{id: "thermostat_mode"}, "auto"), do: gettext("Auto")
  defp value_label(%{id: "button"}, "press"), do: gettext("Pressed")
  defp value_label(%{id: "button"}, "double_press"), do: gettext("Double pressed")
  defp value_label(%{id: "button"}, "long_press"), do: gettext("Long pressed")
  defp value_label(%{id: "button"}, "release"), do: gettext("Released")
  defp value_label(_kind, value), do: to_string(value)

  defp shown(value, %{unit: :ratio}), do: value * 100
  defp shown(value, _kind), do: value

  # Rounded, as 7 / 100 is not exactly what a device means by 0.07.
  defp stored(number, %{unit: :ratio}), do: Float.round(number / 100, 6)
  defp stored(number, _kind), do: number

  defp with_unit(text, kind), do: if(unit = unit(kind), do: "#{text} #{unit}", else: text)

  defp decimals(value, decimals) when decimals in [nil, 0], do: Integer.to_string(round(value))
  defp decimals(value, decimals), do: :erlang.float_to_binary(value / 1, decimals: decimals)

  # Keeps kind labels visible to `mix gettext.extract` while core and
  # integrations stay free of `HuismusWeb.Gettext`.
  @doc false
  def kind_translations do
    [
      gettext_noop("Temperature"),
      gettext_noop("Humidity"),
      gettext_noop("Battery"),
      gettext_noop("Open"),
      gettext_noop("Fan speed"),
      gettext_noop("Smoke"),
      gettext_noop("No smoke"),
      gettext_noop("Problem"),
      gettext_noop("No problem"),
      gettext_noop("Ventilation setpoint"),
      gettext_noop("Filter dirty"),
      gettext_noop("Filter clean"),
      gettext_noop("Switch"),
      gettext_noop("On"),
      gettext_noop("Off"),
      gettext_noop("Brightness"),
      gettext_noop("Color temperature"),
      gettext_noop("Occupancy"),
      gettext_noop("Occupied"),
      gettext_noop("Clear"),
      gettext_noop("Contact"),
      gettext_noop("Water leak"),
      gettext_noop("Dry"),
      gettext_noop("Illuminance"),
      gettext_noop("Target temperature"),
      gettext_noop("Thermostat mode"),
      gettext_noop("Power"),
      gettext_noop("Energy"),
      gettext_noop("Gas"),
      gettext_noop("Button")
    ]
  end
end
