defmodule PinchflatWeb.Sources.SourceLive.IndexTableLiveTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Pinchflat.SourcesFixtures
  import Pinchflat.ProfilesFixtures

  alias Pinchflat.Sources.Source
  alias PinchflatWeb.Sources.SourceLive.IndexTableLive

  test "search resets pagination and limits bulk edits to literal matches across pages", %{conn: conn} do
    first = source_fixture(custom_name: "A%_")
    second = source_fixture(custom_name: "B", collection_name: "a%_ channel")
    other = source_fixture(custom_name: "Another")
    session = Map.put(create_session(), "results_per_page", 1)
    {:ok, view, _} = live_isolated(conn, IndexTableLive, session: session)
    click_element(view, ".pagination-next")
    click_element(view, "input[phx-click=select_all]")
    search = fn term -> view |> form("#source-search", search: term) |> render_change() end
    assert search.(" a%_ ") =~ "Select all 2"
    refute has_element?(view, "button", "Edit 3 selected")
    assert has_element?(view, "#select-source-#{first.id}")
    click_element(view, ".pagination-next")
    assert has_element?(view, "#select-source-#{second.id}")
    click_element(view, "input[phx-click=select_all]")
    click_element(view, "button", "Edit 2 selected")
    render_submit(view, "review", %{"settings" => %{"enabled" => "false"}})
    click_element(view, "button", "Apply changes")
    refute Repo.reload!(first).enabled
    refute Repo.reload!(second).enabled
    assert Repo.reload!(other).enabled
    assert search.("missing") =~ "No matching sources"
    assert search.("") =~ "Select all 3"
  end

  test "rejects the whole edit when a collection stops matching during review", %{conn: conn} do
    first = source_fixture(custom_name: "One", collection_name: "Collection A")
    second = source_fixture(custom_name: "Two", collection_name: "Collection B")
    {:ok, view, _} = live_isolated(conn, IndexTableLive, session: create_session())
    view |> form("#source-search", search: "Collection") |> render_change()
    click_element(view, "input[phx-click=select_all]")
    click_element(view, "button", "Edit 2 selected")
    render_submit(view, "review", %{"settings" => %{"enabled" => "false"}})
    second |> Ecto.Changeset.change(collection_name: "Other") |> Repo.update!()
    assert click_element(view, "button", "Apply changes") =~ "Source list changed"
    assert Repo.reload!(first).enabled
    assert Repo.reload!(second).enabled
  end

  test "shows only completed downloads for the matching source", %{conn: conn} do
    source = source_fixture(custom_name: "Matches")
    Pinchflat.MediaFixtures.media_item_fixture(source_id: source.id)
    Pinchflat.MediaFixtures.media_item_fixture(source_id: source.id, media_filepath: nil)
    Pinchflat.MediaFixtures.media_item_fixture()
    {:ok, view, _} = live_isolated(conn, IndexTableLive, session: create_session())
    view |> form("#source-search", search: "Matches") |> render_change()
    assert has_element?(view, "a[href*='tab-downloaded']", ~r/1\s+video/)
  end

  test "compares known video sizes on the current page and rescales after search", %{conn: conn} do
    small = source_fixture(custom_name: "Alpha")
    big = source_fixture(custom_name: "Beta")
    other = source_fixture(custom_name: "Gamma")

    for {source, bytes} <- [{small, 512}, {small, 512}, {small, nil}, {big, 2048}, {other, 4096}] do
      Pinchflat.MediaFixtures.media_item_fixture(source_id: source.id, media_size_bytes: bytes)
    end

    Pinchflat.MediaFixtures.media_item_fixture(source_id: small.id, media_filepath: nil, media_size_bytes: 9999)

    session = Map.put(create_session(), "results_per_page", 2)
    {:ok, view, _} = live_isolated(conn, IndexTableLive, session: session)
    assert has_element?(view, "#storage-#{small.id}", "1.0 KB")
    assert has_element?(view, "#storage-#{small.id}", "1 unknown")
    assert has_element?(view, "#storage-#{small.id} [style='width: 50.0%']")
    assert has_element?(view, "#storage-#{big.id} [style='width: 100.0%']")
    click_element(view, ".pagination-next")
    assert has_element?(view, "#storage-#{other.id} [style='width: 100.0%']")
    view |> form("#source-search", search: "Alpha") |> render_change()
    assert has_element?(view, "#storage-#{small.id} [style='width: 100.0%']")
  end

  test "distinguishes unknown sizes from empty sources without dividing by zero", %{conn: conn} do
    empty = source_fixture()
    unknown = source_fixture()
    Pinchflat.MediaFixtures.media_item_fixture(source_id: unknown.id, media_size_bytes: nil)
    {:ok, view, _} = live_isolated(conn, IndexTableLive, session: create_session())
    assert has_element?(view, "#storage-#{unknown.id}", "1 unknown")
    refute has_element?(view, "#storage-#{unknown.id} span[x-data]")
    assert has_element?(view, "#storage-#{empty.id}", "0.0 B")
    refute has_element?(view, "[id^=storage-] [style]")
  end

  describe "initial rendering" do
    test "lists all sources", %{conn: conn} do
      source = source_fixture()

      {:ok, _view, html} = live_isolated(conn, IndexTableLive, session: create_session())

      assert html =~ source.custom_name
    end

    test "shows download settings separately from the indexing schedule", %{conn: conn} do
      source_fixture(fast_index: true, cookie_behaviour: :when_needed, download_media: false)
      {:ok, view, html} = live_isolated(conn, IndexTableLive, session: create_session())
      assert html =~ "Every 10 min"
      assert html =~ "When needed"
      assert has_element?(view, "tbody td", "Off")
      refute has_element?(view, "th", "Pending")
    end

    test "omits sources that have marked_for_deletion_at set", %{conn: conn} do
      source = source_fixture(marked_for_deletion_at: DateTime.utc_now())

      {:ok, _view, html} = live_isolated(conn, IndexTableLive, session: create_session())

      refute html =~ source.custom_name
    end

    test "omits sources who's media profile has marked_for_deletion_at set", %{conn: conn} do
      media_profile = media_profile_fixture(marked_for_deletion_at: DateTime.utc_now())
      source = source_fixture(media_profile_id: media_profile.id)

      {:ok, _view, html} = live_isolated(conn, IndexTableLive, session: create_session())

      refute html =~ source.custom_name
    end
  end

  describe "bulk editing" do
    test "preserves selections across pages and leaves mixed settings alone", %{conn: conn} do
      first = source_fixture(custom_name: "A", fast_index: true, index_frequency_minutes: 75)
      second = source_fixture(custom_name: "B", download_media: false, cookie_behaviour: :all_operations)
      third = source_fixture(custom_name: "C")
      session = Map.put(create_session(), "results_per_page", 1)
      {:ok, view, _} = live_isolated(conn, IndexTableLive, session: session)

      click_element(view, "#select-source-#{first.id}")
      click_element(view, "span.pagination-next")
      click_element(view, "#select-source-#{second.id}")

      click_element(view, "button", "Edit 2 selected")
      assert has_element?(view, "#bulk-download_media option", "Mixed")
      assert has_element?(view, "#bulk-settings button[disabled]", "Review changes")
      form = form(view, "#bulk-settings", settings: %{cookie_behaviour: "when_needed"})
      render_change(form)
      assert render_submit(form) =~ "All Operations"
      assert Repo.reload!(first).cookie_behaviour == :disabled
      click_element(view, "button", "Back")
      render_submit(form)
      assert click_element(view, "button", "Apply changes") =~ "Source settings saved"

      assert %{download_media: true, cookie_behaviour: :when_needed, index_frequency_minutes: 75} = Repo.reload!(first)
      assert %{download_media: false, cookie_behaviour: :when_needed} = Repo.reload!(second)
      assert Repo.reload!(third).cookie_behaviour == :disabled
    end

    test "select all includes every page and excludes sources pending deletion", %{conn: conn} do
      first = source_fixture()
      second = source_fixture()
      hidden = source_fixture(marked_for_deletion_at: DateTime.utc_now())
      session = Map.put(create_session(), "results_per_page", 1)
      {:ok, view, _} = live_isolated(conn, IndexTableLive, session: session)

      click_element(view, "input[phx-click=select_all]")
      click_element(view, "button", "Edit 2 selected")
      assert has_element?(view, "#bulk-settings button", "Review changes")

      params = %{"skip_members_only" => "true", "download_media" => "false", "custom_name" => "ignored"}
      render_submit(view, "review", %{"settings" => params})
      click_element(view, "button", "Apply changes")

      for source <- [first, second] do
        assert %{download_media: false, skip_members_only: true} = updated = Repo.reload!(source)
        assert updated.custom_name == source.custom_name
      end

      refute Repo.reload!(hidden).skip_members_only
    end

    test "rejects invalid changes and stale selections without partial updates", %{conn: conn} do
      first = source_fixture()
      second = source_fixture()
      {:ok, view, _} = live_isolated(conn, IndexTableLive, session: create_session())
      click_element(view, "input[phx-click=select_all]")
      click_element(view, "button", "Edit 2 selected")

      params = %{"settings" => %{"enabled" => "false", "cookie_behaviour" => "invalid"}}
      render_submit(view, "review", params)
      assert click_element(view, "button", "Apply changes") =~ "Nothing was changed"
      assert Repo.reload!(first).enabled

      click_element(view, "input[phx-click=select_all]")
      click_element(view, "button", "Edit 2 selected")
      render_submit(view, "review", %{"settings" => %{"enabled" => "false"}})
      second |> Ecto.Changeset.change(download_media: false) |> Repo.update!()
      assert click_element(view, "button", "Apply changes") =~ "Source list changed"
      assert Repo.reload!(first).enabled
    end
  end

  describe "when testing sorting" do
    test "sorts by the custom_name by default", %{conn: conn} do
      source1 = source_fixture(custom_name: "Source_B")
      source2 = source_fixture(custom_name: "Source_A")

      {:ok, view, _html} = live_isolated(conn, IndexTableLive, session: create_session())
      assert render_element(view, "tbody tr:first-child") =~ source2.custom_name
      assert render_element(view, "tbody tr:last-child") =~ source1.custom_name
    end

    test "clicking the row will change the sort direction", %{conn: conn} do
      source1 = source_fixture(custom_name: "Source_B")
      source2 = source_fixture(custom_name: "Source_A")

      {:ok, view, _html} = live_isolated(conn, IndexTableLive, session: create_session())

      # Click the row to change the sort direction
      click_element(view, "th", "Name")

      assert render_element(view, "tbody tr:first-child") =~ source1.custom_name
      assert render_element(view, "tbody tr:last-child") =~ source2.custom_name
    end

    test "clicking a different row will sort by that attribute", %{conn: conn} do
      source1 = source_fixture(custom_name: "Source_A", enabled: true)
      source2 = source_fixture(custom_name: "Source_A", enabled: false)

      {:ok, view, _html} = live_isolated(conn, IndexTableLive, session: create_session())

      # Click the row to change the sort field
      click_element(view, "th", "Enabled?")

      assert render_element(view, "tbody tr:first-child") =~ source2.custom_name
      assert render_element(view, "tbody tr:last-child") =~ source1.custom_name

      # Click the row to again change the sort direcation
      click_element(view, "th", "Enabled?")
      assert render_element(view, "tbody tr:first-child") =~ source1.custom_name
      assert render_element(view, "tbody tr:last-child") =~ source2.custom_name
    end

    test "name is sorted without case sensitivity", %{conn: conn} do
      source1 = source_fixture(custom_name: "Source_B")
      source2 = source_fixture(custom_name: "source_a")

      {:ok, view, _html} = live_isolated(conn, IndexTableLive, session: create_session())

      assert render_element(view, "tbody tr:first-child") =~ source2.custom_name
      assert render_element(view, "tbody tr:last-child") =~ source1.custom_name
    end
  end

  describe "when testing pagination" do
    test "moving to the next page loads new records", %{conn: conn} do
      source1 = source_fixture(custom_name: "Source_A")
      source2 = source_fixture(custom_name: "Source_B")

      session = Map.merge(create_session(), %{"results_per_page" => 1})
      {:ok, view, _html} = live_isolated(conn, IndexTableLive, session: session)

      assert render_element(view, "tbody") =~ source1.custom_name
      refute render_element(view, "tbody") =~ source2.custom_name

      click_element(view, "span.pagination-next")

      refute render_element(view, "tbody") =~ source1.custom_name
      assert render_element(view, "tbody") =~ source2.custom_name
    end
  end

  describe "when testing the enable toggle" do
    test "updates the source's enabled status", %{conn: conn} do
      source = source_fixture(enabled: true)
      {:ok, view, _html} = live_isolated(conn, IndexTableLive, session: create_session())

      view
      |> element(".enabled_toggle_form")
      |> render_change(%{source: %{"enabled" => false}})

      assert %{enabled: false} = Repo.get!(Source, source.id)
    end
  end

  defp click_element(view, selector, text_filter \\ nil) do
    view
    |> element(selector, text_filter)
    |> render_click()
  end

  defp render_element(view, selector) do
    view
    |> element(selector)
    |> render()
  end

  defp create_session do
    %{
      "initial_sort_key" => :custom_name,
      "initial_sort_direction" => :asc,
      "results_per_page" => 10
    }
  end
end
