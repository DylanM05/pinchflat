defmodule Pinchflat.Pages.DownloadQueueLiveTest do
  use PinchflatWeb.ConnCase

  import Phoenix.LiveViewTest
  import Pinchflat.MediaFixtures

  alias Pinchflat.Downloading.DownloadQueue
  alias Pinchflat.Downloading.MediaDownloadWorker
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
    assert render_click(view, "filter", %{"state" => "executing"}) =~ "Running job"
    assert {:ok, 0} = DownloadQueue.change_job("remove", running.id)
    assert Repo.reload!(running).state == "executing"

    assert render_click(view, "filter", %{"state" => "scheduled"}) =~ "Waiting"
    view |> element("button[phx-click=retry]") |> render_click()
    assert Repo.reload!(job).state == "available"
  end

  test "does not change unrelated workers or completed jobs" do
    job = enqueue("Done")
    job |> Ecto.Changeset.change(state: "completed") |> Repo.update!()
    other = Oban.insert!(Pinchflat.Downloading.MediaQualityUpgradeWorker.new(%{}))

    for action <- ~w(prioritize remove retry), id <- [other.id, job.id] do
      assert {:ok, 0} = DownloadQueue.change_job(action, id)
    end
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
end
