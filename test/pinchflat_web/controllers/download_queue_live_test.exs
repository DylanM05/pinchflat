defmodule Pinchflat.Pages.DownloadQueueLiveTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Pinchflat.MediaFixtures

  alias Pinchflat.Downloading.DownloadQueue
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.Downloading.Progress
  alias Pinchflat.Downloading.RetryBlockedWorker
  alias Pinchflat.Pages.DownloadQueueLive
  alias Pinchflat.Pages.HistoryTableLive

  defp enqueue(title, opts \\ []) do
    item = media_item_fixture(title: title, media_filepath: nil)
    {:ok, task} = MediaDownloadWorker.kickoff_with_task(item, %{}, opts)
    Repo.get!(Oban.Job, task.job_id)
  end

  test "shows real jobs in worker order and promotes only waiting downloads", %{conn: conn} do
    first = enqueue("First")
    next = enqueue("Next", priority: 1)
    media_item_fixture(title: "Never queued", media_filepath: nil)
    {:ok, view, html} = live_isolated(conn, DownloadQueueLive)

    refute html =~ "Never queued"
    assert [{%{title: "Next"}, 1}, {%{title: "First"}, 2}] = DownloadQueue.snapshot("available", 1).rows
    view |> element("button[phx-click=prioritize][phx-value-id='#{first.id}']") |> render_click()
    assert [{%{title: "First"}, 1}, _] = DownloadQueue.snapshot("available", 1).rows
    assert Repo.reload!(first).priority == 0

    view |> element("#queued-#{next.id} button[phx-click=details]") |> render_click()
    view |> element("button[phx-click=remove][phx-value-id='#{next.id}']") |> render_click()
    assert Repo.reload!(next).state == "cancelled"
    refute render(view) =~ "Job ##{next.id}"
  end

  test "running and delayed jobs stay out of Up next", %{conn: conn} do
    job = enqueue("Waiting", schedule_in: 600)
    running = enqueue("Running job")
    running |> Ecto.Changeset.change(state: "executing", attempted_at: DateTime.utc_now()) |> Repo.update!()
    {:ok, view, html} = live_isolated(conn, DownloadQueueLive)
    assert html =~ "No downloads in this view"
    assert html =~ "Running job"
    assert {:ok, 0} = DownloadQueue.change_job("remove", running.id)
    assert Repo.reload!(running).state == "executing"

    assert render_click(view, "filter", %{"state" => "scheduled"}) =~ "Waiting"
    view |> element("button[phx-click=retry]") |> render_click()
    assert Repo.reload!(job).state == "available"
  end

  test "refreshes stream progress even while the running job is unchanged", %{conn: conn} do
    job = enqueue("Test video")
    job |> Ecto.Changeset.change(state: "executing", attempted_at: DateTime.utc_now()) |> Repo.update!()
    {:ok, view, html} = live_isolated(conn, DownloadQueueLive)
    refute html =~ "Stream progress"
    assert html =~ "Preparing"
    assert render_click(view, "filter", %{"state" => "scheduled"}) =~ "Test video"

    Progress.track(job.id, fn ->
      data = %{status: :downloading, downloaded: 1024, total: 4096, speed: 512.5, eta: 65}
      Progress.update(data)
      html = render_click(view, "reload_page")
      assert has_element?(view, "progress[aria-label='Stream progress for Test video'][value='25']")
      assert html =~ "25%"
      assert html =~ "513"
      assert has_element?(view, "span", "/s total")
      assert html =~ "ETA 1m 5s"

      Registry.update_value(Progress, job.id, &%{&1 | changed_at: &1.changed_at - 125})
      assert render_click(view, "reload_page") =~ "Waiting for data"
      refute render(view) =~ "/s total"

      Progress.update(%{data | downloaded: 2048, total: nil, eta: nil, speed: nil})
      html = render_click(view, "reload_page")
      assert html =~ "downloaded"
      refute html =~ "ETA"
      refute has_element?(view, "progress")

      Progress.update(%{data | status: :finished})
      assert render_click(view, "reload_page") =~ "Processing stream"
      refute has_element?(view, "progress")
    end)
  end

  test "does not change unrelated workers or completed jobs" do
    job = enqueue("Done")
    job |> Ecto.Changeset.change(state: "completed") |> Repo.update!()
    other = Oban.insert!(Pinchflat.Downloading.MediaQualityUpgradeWorker.new(%{}))

    for action <- ~w(prioritize remove retry), id <- [other.id, job.id] do
      assert {:ok, 0} = DownloadQueue.change_job(action, id)
    end
  end

  test "history puts recent downloads ahead of more recently indexed videos", %{conn: conn} do
    media_item_fixture(title: "Latest download", media_downloaded_at: now())
    media_item_fixture(title: "Older download", media_downloaded_at: now_minus(1, :day))
    {:ok, _, html} = live_isolated(conn, HistoryTableLive, session: %{"media_state" => "downloaded"})
    assert html =~ ~r/Latest download.*Older download/s
    refute html =~ "Indexed At"
  end

  test "blocked downloads appear separately until a file is saved", %{conn: conn} do
    item = media_item_fixture(media_filepath: nil, last_error: "This video is available to this channel's members")
    {:ok, _, pending} = live_isolated(conn, HistoryTableLive, session: %{"media_state" => "pending"})
    refute pending =~ item.title
    {:ok, view, html} = live_isolated(conn, HistoryTableLive, session: %{"media_state" => "blocked"})
    assert html =~ "Membership required"
    {:ok, _} = Pinchflat.Media.update_media_item(item, %{media_filepath: "/downloads/now.mp4"})
    refute render_click(view, "reload_page") =~ item.title
  end

  test "visible job states refresh even when the video itself is unchanged", %{conn: conn} do
    job = enqueue("In queue")
    {:ok, view, html} = live_isolated(conn, HistoryTableLive, session: %{"media_state" => "pending"})
    assert html =~ "Queued"

    for {state, label} <- [
          {"executing", "Downloading"},
          {"retryable", "Retrying"},
          {"scheduled", "Scheduled"},
          {"cancelled", "Waiting for indexing"}
        ] do
      job |> Ecto.Changeset.change(state: state) |> Repo.update!()
      assert render_click(view, "reload_page") =~ label
    end
  end

  test "upcoming streams are waiting, not access errors", %{conn: conn} do
    item =
      media_item_fixture(
        media_filepath: nil,
        last_error: "Media item #4 isn't suitable for download yet. May be an active or processing live stream"
      )

    {:ok, _, html} = live_isolated(conn, HistoryTableLive, session: %{"media_state" => "pending"})
    assert html =~ item.title
    assert html =~ "Upcoming or processing"
    refute html =~ "hero-exclamation-circle"
    assert Pinchflat.Media.pending_download?(item)
  end

  test "retry one clears a hold only once and does not force a download", %{conn: conn} do
    item = media_item_fixture(media_filepath: nil, last_error: "Video unavailable")
    {:ok, view, _} = live_isolated(conn, HistoryTableLive, session: %{"media_state" => "blocked"})
    refute has_element?(view, "button[phx-click=retry]")
    assert view |> element("button[phx-click=review]") |> render_click() =~ "Edit source"
    assert view |> element("button[phx-click=retry]") |> render_click() =~ "Added to the download queue"
    assert Repo.reload!(item).download_hold == nil
    assert {:error, :not_queued} = RetryBlockedWorker.retry(item.id, "all")
    assert [job] = all_enqueued(worker: MediaDownloadWorker)
    assert job.args == %{"id" => item.id}
  end

  test "bulk retry follows the selected reason across pages and respects existing jobs and settings", %{conn: conn} do
    source = Pinchflat.SourcesFixtures.source_fixture()
    attrs = [source_id: source.id, media_filepath: nil, last_error: "Sign in to confirm you're not a bot"]
    for _ <- 1..6, do: media_item_fixture(attrs)
    other = media_item_fixture(media_filepath: nil, last_error: "Video unavailable")
    ignored = media_item_fixture([prevent_download: true] ++ attrs)
    active = media_item_fixture(attrs)
    {:ok, _} = MediaDownloadWorker.kickoff_with_task(active, %{force: true})
    disabled = Pinchflat.SourcesFixtures.source_fixture(download_media: false)
    off = media_item_fixture(Keyword.put(attrs, :source_id, disabled.id))
    {:ok, view, _} = live_isolated(conn, HistoryTableLive, session: %{"media_state" => "blocked"})
    assert view |> element("form") |> render_change(%{"reason" => "verification"}) =~ "Retry all matching"
    view |> element("button[phx-click=retry_all]") |> render_click()
    assert [batch] = all_enqueued(worker: RetryBlockedWorker)
    assert batch.args == %{"reason" => "verification"}
    assert :ok = perform_job(RetryBlockedWorker, batch.args)
    assert length(all_enqueued(worker: MediaDownloadWorker)) == 7
    for item <- [active, off, ignored, other], do: assert(Repo.reload!(item).download_hold)
  end
end
