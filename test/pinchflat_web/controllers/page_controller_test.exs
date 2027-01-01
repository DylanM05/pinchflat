defmodule PinchflatWeb.PageControllerTest do
  use PinchflatWeb.ConnCase

  alias Pinchflat.Settings

  describe "GET /storage" do
    import Pinchflat.MediaFixtures
    import Pinchflat.SourcesFixtures

    test "ranks downloads by their library share and links their current profile", %{conn: conn} do
      profile = Pinchflat.ProfilesFixtures.media_profile_fixture(name: "Archive")
      small = source_fixture(custom_name: "Alpha", media_profile_id: profile.id)
      big = source_fixture(custom_name: "Beta", media_profile_id: profile.id)
      media_item_fixture(source_id: small.id, media_size_bytes: 1024)
      media_item_fixture(source_id: small.id, media_size_bytes: nil)
      media_item_fixture(source_id: big.id, media_size_bytes: 3072)
      media_item_fixture(source_id: small.id, media_filepath: nil, media_size_bytes: 9999)

      doc = conn |> get(~p"/storage") |> html_response(200) |> Floki.parse_document!()
      assert Floki.attribute(doc, "[id^=storage-]", "id") == ["storage-#{big.id}", "storage-#{small.id}"]
      row = Floki.find(doc, "#storage-#{small.id}")
      assert Floki.text(row) =~ "25.0%"
      assert Floki.text(row) =~ "1 unknown"
      assert Floki.attribute(row, "a", "href") == ["/sources/#{small.id}", "/media_profiles/#{profile.id}"]

      html = conn |> get(~p"/storage?group=profiles") |> html_response(200)
      assert html =~ "Archive"
      assert html =~ "2 sources"
      assert html =~ "3 videos"
      assert html =~ "100.0%"
      assert Floki.text(Floki.parse_document!(html)) =~ "4.0 KB"
    end

    test "distinguishes empty, missing and zero sizes", %{conn: conn} do
      assert html_response(get(conn, ~p"/storage"), 200) =~ "Your downloads will appear here"
      source = source_fixture()
      media_item_fixture(source_id: source.id, media_size_bytes: nil)
      assert html_response(get(conn, ~p"/storage"), 200) =~ "Size unknown"
      media_item_fixture(source_id: source.id, media_size_bytes: 0)
      html = html_response(get(conn, ~p"/storage"), 200)
      assert Floki.text(Floki.parse_document!(html)) =~ "0.0 B"
      assert html =~ "1 unknown"
    end

    test "keeps the same denominator on later pages", %{conn: conn} do
      for n <- 1..21 do
        source = source_fixture(custom_name: "Channel #{n}")
        media_item_fixture(source_id: source.id, media_size_bytes: 1024)
      end

      html = html_response(get(conn, ~p"/storage?page=2"), 200)
      assert html =~ "Page 2 of 2"
      assert html =~ "Channel 21"
      assert html =~ "4.8%"
      assert Floki.text(Floki.parse_document!(html)) =~ "21.0 KB"
    end
  end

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
      assert html =~ ~s(href="/storage")
      assert html =~ ~s(href="#tab-downloaded")
      refute html =~ "Active Tasks"
      refute html =~ "history-pending"
      assert html =~ ~s(alt="Pinchflat+")
      assert html =~ "Pinchflat+ #{Application.spec(:pinchflat, :vsn)}"
    end
  end
end
