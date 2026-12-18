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

  @relative_humidity 0x0405
  @measured_value 0x0000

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
