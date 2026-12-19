defmodule Huismus.Matter.FakeSensor do
  @moduledoc """
  A Matter humidity sensor with a shade, played by MatterEx, so tests can
  commission something without a real device.

  Its processes have global names, so tests that use it cannot run async.
  """
  use MatterEx.Device, vendor: :test, product: :temperature_sensor

  endpoint(:bathroom, :humidity_sensor)
  endpoint(:living_room, :window_covering)

  @doc """
  Starts the sensor under the calling test, in commissioning mode with
  `passcode`. Returns the UDP port it listens on.
  """
  def serve(passcode) do
    ExUnit.Callbacks.start_supervised!(__MODULE__)

    # No :mdns option, so it does not announce itself on the network.
    node =
      ExUnit.Callbacks.start_supervised!({
        MatterEx.Node,
        # Sends a change held back by a subscription's min interval soon after.
        device: __MODULE__,
        port: 0,
        tcp: false,
        passcode: passcode,
        salt: :crypto.strong_rand_bytes(32),
        iterations: 1000,
        sub_check_interval: 200
      })

    MatterEx.Node.port(node)
  end
end
