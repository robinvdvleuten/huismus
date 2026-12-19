defmodule Huismus.Matter.Device do
  @moduledoc """
  What a commissioned device offers, read over a CASE session: its endpoints
  and the measurements Huismus uses.

  A bridge such as an Aqara hub shows each sensor behind it as an endpoint of
  its own.
  """

  alias Huismus.Matter.Interaction

  @descriptor 0x001D
  @device_type_list 0x0000
  @server_list 0x0001

  @parts_list 0x0003

  @temperature 0x0402
  @relative_humidity 0x0405
  @measured_value 0x0000
  @smoke_co_alarm 0x005C
  @expressed_state 0x0000
  @window_covering 0x0102
  @current_position_lift_percent_100ths 0x000E
  @power_source 0x002F
  @bat_percent_remaining 0x000C
  # Bridges name the devices behind them here.
  @bridged_device_basic_information 0x0039
  @node_label 0x0005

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

  @doc """
  The attributes `readings/1` turns into readings, as paths for
  `Interaction.read/2` or `Interaction.subscribe/4`.
  """
  def reading_paths do
    [
      %{cluster: @bridged_device_basic_information, attribute: @node_label},
      %{cluster: @descriptor, attribute: @parts_list},
      %{cluster: @temperature, attribute: @measured_value},
      %{cluster: @relative_humidity, attribute: @measured_value},
      %{cluster: @smoke_co_alarm, attribute: @expressed_state},
      %{cluster: @window_covering, attribute: @current_position_lift_percent_100ths},
      %{cluster: @power_source, attribute: @bat_percent_remaining}
    ]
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
      case reading(cluster, attribute, value) do
        nil ->
          devices

        {key, reading} ->
          owner = Map.get(owners, endpoint, endpoint)
          device = Map.get(devices, owner, %{name: names[owner]})
          Map.put(devices, owner, Map.put(device, key, reading))
      end
    end)
  end

  # Hundredths of a degree, a percent, and of how far it is closed.
  defp reading(@temperature, @measured_value, value), do: {:temperature, hundredths(value)}
  defp reading(@relative_humidity, @measured_value, value), do: {:humidity, hundredths(value)}

  defp reading(@window_covering, @current_position_lift_percent_100ths, value),
    do: {:position, hundredths(value)}

  defp reading(@smoke_co_alarm, @expressed_state, value),
    do: {:smoke, Map.get(@smoke_states, value, :unknown)}

  # In half percents.
  defp reading(@power_source, @bat_percent_remaining, value),
    do: {:battery, value && round(value / 2)}

  defp reading(_cluster, _attribute, _value), do: nil

  defp hundredths(nil), do: nil
  defp hundredths(value), do: value / 100

  @doc """
  Lists the device's endpoints: `%{endpoint => %{device_types: [id],
  clusters: [id]}}`.
  """
  def endpoints(channel) do
    paths = [
      %{cluster: @descriptor, attribute: @device_type_list},
      %{cluster: @descriptor, attribute: @server_list}
    ]

    with {:ok, channel, values} <- Interaction.read(channel, paths) do
      endpoints =
        Enum.reduce(values, %{}, fn {{endpoint, @descriptor, attribute}, value}, endpoints ->
          endpoint_info = Map.get(endpoints, endpoint, %{device_types: [], clusters: []})
          Map.put(endpoints, endpoint, put_descriptor(endpoint_info, attribute, value))
        end)

      {:ok, channel, endpoints}
    end
  end

  @doc """
  Reads the relative humidity of every endpoint that measures it, in percent:
  `%{endpoint => 61.8}`. A sensor without a reading yet reports `nil`.
  """
  def humidity(channel) do
    with {:ok, channel, values} <-
           Interaction.read(channel, [%{cluster: @relative_humidity, attribute: @measured_value}]) do
      # The device reports hundredths of a percent.
      {:ok, channel,
       Map.new(values, fn {{endpoint, _cluster, _attribute}, value} ->
         {endpoint, value && value / 100}
       end)}
    end
  end

  defp put_descriptor(endpoint, @device_type_list, types),
    do: %{endpoint | device_types: Enum.map(types, & &1[0])}

  defp put_descriptor(endpoint, @server_list, clusters), do: %{endpoint | clusters: clusters}
end
