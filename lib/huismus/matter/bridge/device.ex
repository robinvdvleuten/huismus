defmodule Huismus.Matter.Bridge.Device do
  @moduledoc """
  The endpoints Huismus shows as a Matter bridge: an Aggregator, and behind
  it the Itho as a fan.

  MatterEx gives every endpoint one device type and lists parts on the root
  only, so `Huismus.Matter.Bridge` sets the rest after start.
  """

  # MatterEx has no name for the Aggregator's device type.
  @aggregator_device_type 0x000E

  # The development certificates MatterEx ships are for vendor 0xFFF1 and
  # product 0x8000, so the product has to match them.
  use MatterEx.Device, vendor: :test, product: :matter_example, product_name: "Huismus"

  endpoint(:aggregator, device_type: @aggregator_device_type)

  endpoint :itho, device_type: :fan, auto_required_clusters: true do
    cluster(Huismus.Matter.Bridge.BridgedDeviceBasicInformation)
  end

  @doc "Commissioning identity matching this device's MatterEx declaration."
  def identity do
    [
      vendor: :test,
      product: :matter_example,
      device_name: "Huismus",
      device_type: @aggregator_device_type
    ]
  end
end
