defmodule PinchflatWeb.Pages.JobTableLiveTest do
  use PinchflatWeb.ConnCase

  import Ecto.Query, warn: false
  import Phoenix.LiveViewTest
  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Pages.JobTableLive
  alias Pinchflat.Downloading.MediaDownloadWorker
  alias Pinchflat.FastIndexing.FastIndexingWorker

  describe "initial rendering" do
    test "keeps downloads in the queue and hides inactive tasks", %{conn: conn} do
      {_source, media_item, _, _} = create_media_item_job()
      {scheduled, _, _} = create_source_job(:scheduled)
      {:ok, _view, html} = live_isolated(conn, JobTableLive, session: %{})

      refute html =~ media_item.title
      refute html =~ scheduled.custom_name
      refute html =~ "Nothing Here!"
    end

    test "shows the source custom name", %{conn: conn} do
      {source, _task, _job} = create_source_job()
      {:ok, _view, html} = live_isolated(conn, JobTableLive, session: %{})

      assert html =~ "Checking feed for"
      assert html =~ source.custom_name
    end

    test "shows a source link", %{conn: conn} do
      {source, _task, _job} = create_source_job()
      {:ok, _view, html} = live_isolated(conn, JobTableLive, session: %{})

      assert html =~ ~p"/sources/#{source.id}"
    end

    test "refreshes tasks and attention together after a burst of changes", %{conn: conn} do
      {:ok, view, _html} = live_isolated(conn, JobTableLive, session: %{})
      {source, _, _} = create_source_job()

      for _ <- 1..20, do: PinchflatWeb.Endpoint.broadcast("job:state", "change", nil)

      refute render(view) =~ source.custom_name
      assert_push_event(view, "attention", %{count: 0}, 2000)
      assert render(view) =~ source.custom_name
      refute_push_event(view, "attention", _)
    end
  end

  defp create_media_item_job(job_state \\ :executing) do
    source = source_fixture()
    media_item = media_item_fixture(source_id: source.id)
    {:ok, task} = MediaDownloadWorker.kickoff_with_task(media_item)

    Oban.Job
    |> where([j], j.id == ^task.job_id)
    |> Repo.update_all(set: [state: to_string(job_state)])

    job = Repo.get!(Oban.Job, task.job_id)

    {source, media_item, task, job}
  end

  defp create_source_job(job_state \\ :executing) do
    source = source_fixture()
    {:ok, task} = FastIndexingWorker.kickoff_with_task(source)

    Oban.Job
    |> where([j], j.id == ^task.job_id)
    |> Repo.update_all(set: [state: to_string(job_state)])

    job = Repo.get!(Oban.Job, task.job_id)

    {source, task, job}
  end
end
