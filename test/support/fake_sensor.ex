defmodule Huismus.Matter.FakeSensor do
  @moduledoc """
  A Matter humidity sensor played by MatterEx, so tests can commission
  something without a real device.
  """
  use MatterEx.Device, vendor: :test, product: :temperature_sensor

  endpoint(:bathroom, :humidity_sensor)
end
