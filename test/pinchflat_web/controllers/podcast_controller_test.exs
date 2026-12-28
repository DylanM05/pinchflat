defmodule PinchflatWeb.PodcastControllerTest do
  use PinchflatWeb.ConnCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Settings

  test "includes the configured path once in OPML and RSS links", %{conn: conn} do
    endpoint = PinchflatWeb.Endpoint
    url = endpoint.config(:url)

    set_url = fn value ->
      Phoenix.Config.put(endpoint, :url, value)
      Phoenix.Endpoint.Supervisor.warmup(endpoint)
    end

    on_exit(fn -> set_url.(url) end)
    set_url.(Keyword.put(url, :path, "/apps/pinchflat"))

    source = source_with_metadata_attachments()
    item = media_item_with_attachments(%{source_id: source.id})
    conn = put_req_header(conn, "x-forwarded-proto", "https")
    base = "https://www.example.com/apps/pinchflat"

    opml = get(conn, "/sources/opml.xml?route_token=#{Settings.get!(:route_token)}")
    assert opml.resp_body =~ "#{base}/sources/#{source.uuid}/feed.xml"

    rss = get(conn, "/sources/#{source.uuid}/feed.xml")
    assert rss.resp_body =~ "#{base}/sources/#{source.uuid}/feed.xml"
    assert rss.resp_body =~ "#{base}/sources/#{source.uuid}/feed_image.jpg"
    assert rss.resp_body =~ "#{base}/media/#{item.uuid}/stream.mp4"
    assert rss.resp_body =~ "#{base}/media/#{item.uuid}/episode_image.jpg"
  end

  describe "opml_feed" do
    test "renders the XML document", %{conn: conn} do
      source = source_fixture()
      route_token = Settings.get!(:route_token)

      conn = get(conn, ~p"/sources/opml.xml?#{[route_token: route_token]}")

      assert conn.status == 200
      assert {"content-type", "application/opml+xml; charset=utf-8"} in conn.resp_headers
      assert {"content-disposition", "inline"} in conn.resp_headers
      assert conn.resp_body =~ ~s"http://www.example.com/sources/#{source.uuid}/feed.xml"
      assert conn.resp_body =~ "text=\"#{source.custom_name}\""
    end

    test "returns 401 if the route token is incorrect", %{conn: conn} do
      conn = get(conn, ~p"/sources/opml.xml?route_token=incorrect")

      assert conn.status == 401
      assert conn.resp_body == "Unauthorized"
    end

    test "returns 401 if the route token is missing", %{conn: conn} do
      conn = get(conn, ~p"/sources/opml.xml")

      assert conn.status == 401
      assert conn.resp_body == "Unauthorized"
    end
  end

  describe "rss_feed" do
    test "renders the XML document", %{conn: conn} do
      source = source_fixture()

      conn = get(conn, ~p"/sources/#{source.uuid}/feed" <> ".xml")

      assert conn.status == 200
      assert {"content-type", "application/rss+xml; charset=utf-8"} in conn.resp_headers
      assert {"content-disposition", "inline"} in conn.resp_headers
    end
  end

  describe "feed_image" do
    test "returns a feed image if one can be found", %{conn: conn} do
      source = source_with_metadata_attachments()

      conn = get(conn, ~p"/sources/#{source.uuid}/feed_image" <> ".jpg")

      assert conn.status == 200
      assert {"content-type", "image/jpeg; charset=utf-8"} in conn.resp_headers
      assert conn.resp_body == File.read!(source.metadata.poster_filepath)
    end

    test "returns 404 if an image cannot be found", %{conn: conn} do
      source = source_fixture()

      conn = get(conn, ~p"/sources/#{source.uuid}/feed_image" <> ".jpg")

      assert conn.status == 404
      assert conn.resp_body == "Image not found"
    end
  end

  describe "episode_image" do
    test "returns an episode image if one can be found", %{conn: conn} do
      media_item = media_item_with_attachments()

      conn = get(conn, ~p"/media/#{media_item.uuid}/episode_image" <> ".jpg")

      assert conn.status == 200
      assert {"content-type", "image/jpeg; charset=utf-8"} in conn.resp_headers
      assert conn.resp_body == File.read!(media_item.thumbnail_filepath)
    end

    test "returns 404 if an image cannot be found", %{conn: conn} do
      media_item = media_item_fixture()

      conn = get(conn, ~p"/media/#{media_item.uuid}/episode_image" <> ".jpg")

      assert conn.status == 404
      assert conn.resp_body == "Image not found"
    end
  end
end
