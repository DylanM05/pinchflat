defmodule PinchflatWeb.AppLinksTest do
  use PinchflatWeb.ConnCase

  test "links to Pinchflat+ and keeps the EFF donation option", %{conn: conn} do
    html = html_response(get(conn, ~p"/?onboarding=0"), 200)
    assert html =~ ~s(href="https://github.com/DylanM05/pinchflat-plus")
    assert html =~ ~s(href="https://supporters.eff.org/donate")
    refute html =~ "github.com/kieraneglin/pinchflat"
  end
end
