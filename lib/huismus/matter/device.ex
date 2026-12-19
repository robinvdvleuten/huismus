defmodule Huismus.Matter.Device do
  @moduledoc """
  The measurements Huismus reads from a commissioned device, and how the
  attribute values it reports become readings per device.

  A bridge such as an Aqara hub shows each sensor behind it as an endpoint of
  its own.
  """

  @descriptor 0x001D
  @parts_list 0x0003
  # Bridges name the devices behind them here.
  @bridged_device_basic_information 0x0039
  @node_label 0x0005

  @temperature 0x0402
  @relative_humidity 0x0405
  @measured_value 0x0000
  @smoke_co_alarm 0x005C
  @expressed_state 0x0000
  @window_covering 0x0102
  @current_position_lift_percent_100ths 0x000E
  @power_source 0x002F
  @bat_percent_remaining 0x000C

  # Each reading, in the order the page shows them: its cluster, its attribute
  # and the unit the device reports it in.
  @readings [
    temperature: {@temperature, @measured_value, :hundredths},
    humidity: {@relative_humidity, @measured_value, :hundredths},
    smoke: {@smoke_co_alarm, @expressed_state, :smoke_state},
    position: {@window_covering, @current_position_lift_percent_100ths, :hundredths},
    battery: {@power_source, @bat_percent_remaining, :half_percent}
  ]

  @by_attribute Map.new(@readings, fn {key, {cluster, attribute, unit}} ->
                  {{cluster, attribute}, {key, unit}}
                end)

  @smoke_states %{
    0 => :normal,
    1 => :smoke,
    2 => :co,
    3 => :battery_low,
    4 => :testing,
    5 => :hardware_fault,
    6 => :end_of_service,
    7 => :smoke_elsewhere,
    8 => :co_elsewhere
  }

  @doc "The keys of the readings a device can have, in the order to show them."
  def reading_keys, do: Keyword.keys(@readings)

  @doc """
  The attributes `readings/1` turns into readings, as paths for
  `Interaction.subscribe/4`.
  """
  def reading_paths do
    owners = [
      %{cluster: @bridged_device_basic_information, attribute: @node_label},
      %{cluster: @descriptor, attribute: @parts_list}
    ]

    owners ++
      for {_key, {cluster, attribute, _unit}} <- @readings,
          do: %{cluster: cluster, attribute: attribute}
  end

  @doc """
  Turns attribute values read from `reading_paths/0` into one entry per
  device: `%{endpoint => %{name: "Aqara Temp/Humidity Sensor T1",
  temperature: 16.67, humidity: 74.04, battery: 100}}`.

  A bridge shows a device behind it as an endpoint with a name, whose parts
  are endpoints with the measurements; those land on the named endpoint.
  Only the readings a device has are in its map; a reading the device has
  not measured yet is nil. `:position` is how far a curtain is closed, and
  `:smoke` the state of a smoke alarm, such as `:normal` or `:smoke`.
  """
  def readings(values) do
    names =
      for {{endpoint, @bridged_device_basic_information, @node_label}, name} <- values,
          into: %{},
          do: {endpoint, name}

    owners =
      for {{endpoint, @descriptor, @parts_list}, parts} <- values,
          Map.has_key?(names, endpoint),
          part <- parts,
          into: %{},
          do: {part, endpoint}

    Enum.reduce(values, %{}, fn {{endpoint, cluster, attribute}, value}, devices ->
      case @by_attribute[{cluster, attribute}] do
        nil ->
          devices

        {key, unit} ->
          owner = Map.get(owners, endpoint, endpoint)
          device = Map.get(devices, owner, %{name: names[owner]})
          Map.put(devices, owner, Map.put(device, key, convert(unit, value)))
      end
    end)
  end

  defp convert(:smoke_state, value), do: Map.get(@smoke_states, value, :unknown)
  defp convert(_unit, nil), do: nil
  defp convert(:hundredths, value), do: value / 100
  defp convert(:half_percent, value), do: round(value / 2)
end
