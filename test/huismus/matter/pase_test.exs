defmodule Huismus.Matter.PASETest do
  use ExUnit.Case, async: true

  alias Huismus.Matter.PASE

  test "gives up when no device answers" do
    {:ok, silent} = :gen_udp.open(0, [:binary, active: false])
    {:ok, port} = :inet.port(silent)

    assert {:error, :timeout} =
             PASE.establish({127, 0, 0, 1}, port, 20_202_021, attempt_timeout: 10)
  end
end
