defmodule Huismus.Matter.PASE do
  @moduledoc """
  Opens a PASE session to a Matter device whose commissioning window is
  open, with Huismus as the commissioner.

  The passcode from the setup code proves Huismus may commission the device.
  The session that comes out encrypts everything the commissioning needs next.
  """

  alias Huismus.Matter.Channel
  alias MatterEx.PASE

  @doc """
  Opens a PASE session to the device at `address` (an IP tuple) and `port`.

  Returns `{:ok, channel}` with the session set. The channel's socket belongs
  to the calling process; `Channel.close/1` closes it.
  """
  def establish(address, port, passcode, opts \\ []) do
    with {:ok, channel} <- Channel.open(address, port, opts) do
      pase = PASE.new_commissioner(passcode: passcode, local_session_id: random_session_id())
      {:send, opcode, payload, pase} = PASE.initiate(pase)

      case run(channel, Channel.new_exchange_id(), pase, opcode, payload) do
        {:ok, channel} ->
          {:ok, channel}

        {:error, reason} ->
          Channel.close(channel)
          {:error, reason}
      end
    end
  end

  defp run(channel, exchange_id, pase, opcode, payload) do
    with {:ok, channel, reply} <-
           Channel.request(channel, exchange_id, :secure_channel, opcode, payload) do
      case PASE.handle(pase, reply.opcode, reply.payload) do
        {:send, opcode, payload, pase} ->
          run(channel, exchange_id, pase, opcode, payload)

        {:established, session, _pase} ->
          # The StatusReport asked for an acknowledgement, still unencrypted.
          channel = Channel.acknowledge(channel, exchange_id)
          {:ok, Channel.put_session(channel, session)}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  # Session id 0 means "unsecured", so it cannot be ours.
  defp random_session_id, do: :rand.uniform(0xFFFE)
end
