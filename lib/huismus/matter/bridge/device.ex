defmodule Huismus.Matter.Bridge.Device do
  @moduledoc """
  The endpoints Huismus shows as a Matter bridge: an Aggregator, and behind
  it the Itho as a fan.

  MatterEx gives every endpoint one device type and lists parts on the root
  only, so `Huismus.Matter.Bridge` sets the rest after start.
  """

  # The development certificates MatterEx ships are for vendor 0xFFF1 and
  # product 0x8000, so the product has to match them.
  use MatterEx.Device, vendor: :test, product: :matter_example, product_name: "Huismus"

  # MatterEx has no name for the Aggregator's device type.
  endpoint(:aggregator, device_type: 0x000E)

  endpoint :itho, device_type: :fan, auto_required_clusters: true do
    cluster(Huismus.Matter.Bridge.BridgedDeviceBasicInformation)
  end
end
