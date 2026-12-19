defmodule HuismusWeb.ConnCase do
  @moduledoc """
  The test case for tests that need a connection to the endpoint.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      @endpoint HuismusWeb.Endpoint

      use HuismusWeb, :verified_routes

      import Plug.Conn
      import Phoenix.ConnTest
      import HuismusWeb.ConnCase
    end
  end

  setup _tags do
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end
end
