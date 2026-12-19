defmodule Huismus.Matter.DeviceReadingsTest do
  use ExUnit.Case, async: true

  alias Huismus.Matter.Device

  # As an Aqara Hub M3 reported them: a T1 sensor on endpoint 6 with its
  # measurements on 7 and 8, a smoke alarm on 4 and a curtain motor on 2.
  @values %{
    {0, 0x1D, 3} => [1, 2, 4, 6, 7, 8],
    {1, 0x1D, 3} => [2, 4, 6, 7, 8],
    {2, 0x1D, 3} => [],
    {2, 0x39, 5} => "Aqara Roller Shade Driver E1",
    {2, 0x2F, 12} => 84,
    {2, 0x0102, 14} => 9200,
    {4, 0x1D, 3} => [],
    {4, 0x39, 5} => "Aqara Smart Smoke Detector EU",
    {4, 0x2F, 12} => 112,
    {4, 0x5C, 0} => 0,
    {6, 0x1D, 3} => [7, 8],
    {6, 0x39, 5} => "Aqara Temp/Humidity Sensor T1",
    {6, 0x2F, 12} => 200,
    {7, 0x1D, 3} => [],
    {7, 0x0402, 0} => 1667,
    {8, 0x1D, 3} => [],
    {8, 0x0405, 0} => 7404
  }

  test "gathers the readings of a bridged device on its named endpoint" do
    assert Device.readings(@values) == %{
             2 => %{name: "Aqara Roller Shade Driver E1", battery: 42, position: 92.0},
             4 => %{name: "Aqara Smart Smoke Detector EU", battery: 56, smoke: :normal},
             6 => %{
               name: "Aqara Temp/Humidity Sensor T1",
               battery: 100,
               temperature: 16.67,
               humidity: 74.04
             }
           }
  end

  test "keeps a sensor that is not behind a bridge on its own endpoint" do
    assert Device.readings(%{{1, 0x0405, 0} => nil}) == %{1 => %{name: nil, humidity: nil}}
  end
end
