defmodule Huismus.Matter.SetupCodeTest do
  use ExUnit.Case, async: true

  alias Huismus.Matter.SetupCode

  test "reads the passcode and short discriminator from a manual code" do
    code = MatterEx.SetupPayload.manual_pairing_code(discriminator: 0xA00, passcode: 20_202_021)

    assert {:ok, %{passcode: 20_202_021, short_discriminator: 0xA}} = SetupCode.parse(code)
  end

  test "accepts the dashes and spaces apps print" do
    assert {:ok, %{passcode: 20_202_021}} = SetupCode.parse("3497-011-2332")
    assert {:ok, %{passcode: 20_202_021}} = SetupCode.parse("3497 011 2332")
  end

  test "refuses a wrong check digit, a wrong length and letters" do
    for code <- ["34970112333", "3497011233", "349701123321", "3497O112332"] do
      assert {:error, :invalid_setup_code} = SetupCode.parse(code)
    end
  end
end
