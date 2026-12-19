defmodule Huismus.Matter.PASE do
  @moduledoc """
  Opens a PASE session to a Matter device whose commissioning window is
  open, with Huismus as the commissioner.

  The passcode from the setup code proves Huismus may commission the device.
  The session that comes out encrypts everything the commissioning needs next.
  """

  alias Huismus.Matter.Channel

  @doc """
  Opens a PASE session to the device at `address` (an IP tuple) and `port`.
  Returns `{:ok, channel}` as `Channel.establish/5` does.
  """
  def establish(address, port, passcode, opts \\ []) do
    pase =
      MatterEx.PASE.new_commissioner(
        passcode: passcode,
        local_session_id: Channel.new_session_id()
      )

    Channel.establish(address, port, MatterEx.PASE, pase, opts)
  end
end
