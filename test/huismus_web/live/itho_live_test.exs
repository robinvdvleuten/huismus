defmodule HuismusWeb.IthoLiveTest do
  # Huismus.Itho is shared.
  use HuismusWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  test "shows whether the add-on is online", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/integrations")
    itho = find_live_child(view, "itho")

    Huismus.Itho.record("itho/lwt", "online")
    assert has_element?(itho, "#itho-online", "Connected")
    assert has_element?(itho, "#itho-last-seen")

    Huismus.Itho.record("itho/lwt", "offline")
    assert has_element?(itho, "#itho-online", "Cannot be reached")
  end
end
