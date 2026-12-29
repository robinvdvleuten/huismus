defmodule Huismus.Matter.SetupCode do
  @moduledoc """
  Reads the 11-digit manual pairing code a Matter device or app shows,
  such as `3497-011-2332`.
  """

  import Bitwise

  @doc "Formats an 11-digit manual pairing code as `XXXX-XXX-XXXX`."
  def format(code) when is_binary(code),
    do: String.replace(code, ~r/^(\d{4})(\d{3})(\d{4})$/, "\\1-\\2-\\3")

  @doc """
  Returns the passcode and the short discriminator the code holds.

  The short discriminator is the top 4 bits of the device's 12-bit
  discriminator, which is all an 11-digit code carries.
  """
  # shortcut: 21-digit codes (with vendor and product id) are refused; add them
  # when a device only offers one.
  def parse(code) when is_binary(code) do
    digits = String.replace(code, ~r/[\s-]/, "")

    with <<d1, chunk2::binary-5, chunk3::binary-4, _check>> when d1 in ?0..?7 <- digits,
         {chunk2, ""} <- Integer.parse(chunk2),
         {chunk3, ""} <- Integer.parse(chunk3) do
      digit1 = d1 - ?0
      short_discriminator = (digit1 &&& 0x3) <<< 2 ||| chunk2 >>> 14
      passcode = (chunk3 &&& 0x1FFF) <<< 14 ||| (chunk2 &&& 0x3FFF)
      flow = digit1 >>> 2

      expected =
        MatterEx.SetupPayload.manual_pairing_code(
          discriminator: short_discriminator <<< 8,
          passcode: passcode,
          flow: flow
        )

      if flow == 0 and expected == digits,
        do: {:ok, %{passcode: passcode, short_discriminator: short_discriminator}},
        else: {:error, :invalid_setup_code}
    else
      _ -> {:error, :invalid_setup_code}
    end
  rescue
    # manual_pairing_code/1 raises on passcodes the spec forbids, such as 11111111.
    ArgumentError -> {:error, :invalid_setup_code}
  end
end
