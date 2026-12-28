defmodule PinchflatWeb.PageControllerTest do
  use PinchflatWeb.ConnCase

  alias Pinchflat.Settings

  describe "GET / when testing onboarding" do
    test "sets the onboarding setting to true when onboarding", %{conn: conn} do
      _conn = get(conn, ~p"/")
      assert Settings.get!(:onboarding)
    end

    test "displays the onboarding page when onboarding is forced", %{conn: conn} do
      Settings.set(onboarding: false)

      conn = get(conn, ~p"/?onboarding=1")
      assert html_response(conn, 200) =~ "Welcome to Pinchflat+"
    end

    test "sets the onboarding setting to false if you pass the corrent query param", %{conn: conn} do
      conn = get(conn, ~p"/")
      assert Settings.get!(:onboarding)

      _conn = get(conn, ~p"/?onboarding=0")
      refute Settings.get!(:onboarding)
    end

    test "marks the active navigation link and labels global search", %{conn: conn} do
      Settings.set(onboarding: false)
      html = conn |> get(~p"/") |> html_response(200)
      assert html =~ ~s(aria-current="page")
      assert html =~ ~s(aria-label="Search all media")
    end

    test "displays the home page when not onboarding", %{conn: conn} do
      Settings.set(onboarding: false)

      conn = get(conn, ~p"/")
      html = html_response(conn, 200)
      assert html =~ "MENU"
      assert html =~ ~s(href="#tab-queue")
      assert html =~ "Needs attention"
      assert html =~ "Downloaded videos"
      assert html =~ "Library size"
      assert html =~ ~s(href="#tab-downloaded")
      refute html =~ "Active Tasks"
      refute html =~ "history-pending"
      assert html =~ ~s(alt="Pinchflat+")
      assert html =~ "Pinchflat+ #{Application.spec(:pinchflat, :vsn)}"
    end
  end
end
