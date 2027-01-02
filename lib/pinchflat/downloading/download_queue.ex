defmodule Pinchflat.Downloading.DownloadQueue do
  @moduledoc "A paginated view of actual download jobs, independent of media eligibility."
  import Ecto.Query

  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Repo
  alias Pinchflat.Sources.SourcesQuery
  alias Pinchflat.Tasks.Task
  alias Pinchflat.Utils.NumberUtils
  alias Pinchflat.Downloading.MediaDownloadWorker

  @worker Oban.Worker.to_string(MediaDownloadWorker)
  @states ~w(available executing retryable scheduled)
  @limit 10

  # Fetch only active states for the visible page. A forced job can coexist
  # with an ordinary one, so prefer the running job when both are present.
  def states_for(items) do
    ids = Enum.map(items, & &1.id)

    from(t in Task,
      join: j in subquery(jobs()),
      on: j.id == t.job_id,
      where: t.media_item_id in ^ids,
      select: {t.media_item_id, j.state}
    )
    |> Repo.all()
    |> Enum.sort_by(fn {_, state} -> state == "executing" end)
    |> Map.new()
  end

  @doc "Skip existing downloads during queue catch-up. Oban still enforces uniqueness at insertion."
  def without_active_downloads(query) do
    active =
      from t in Task,
        join: j in assoc(t, :job),
        where: t.media_item_id == parent_as(:media_item).id,
        where: j.worker == @worker and j.state in @states,
        select: 1

    from m in query, as: :media_item, where: not exists(active)
  end

  def api_query do
    matching_task =
      from t in Task,
        where: t.job_id == parent_as(:job).id and t.media_item_id == parent_as(:media).id,
        select: 1

    from j in jobs(),
      as: :job,
      # SQLite needs the literal predicate to use the partial index for ordered seeks.
      where: fragment("? IN ('available','scheduled','retryable','executing')", j.state),
      join: m in MediaItem,
      as: :media,
      on: m.id == fragment("json_extract(?, '$.id')", j.args),
      join: s in subquery(select(SourcesQuery.visible(""), [s], %{id: s.id})),
      on: s.id == m.source_id,
      where: fragment("json_type(?, '$.id') = 'integer'", j.args) and m.id > 0,
      where: exists(matching_task),
      select: %{id: j.id, media_id: m.id, source_id: s.id, title: m.title, state: j.state, scheduled_at: j.scheduled_at}
  end

  def snapshot(state, page) when state in @states do
    counts =
      jobs()
      |> group_by([j], j.state)
      |> select([j], {j.state, count(j.id)})
      |> Repo.all()
      |> Map.new()

    total_pages = max(ceil(Map.get(counts, state, 0) / @limit), 1)
    page = NumberUtils.clamp(page, 1, total_pages)
    offset = (page - 1) * @limit

    running = if Map.has_key?(counts, "executing"), do: rows("executing", 0, counts["executing"]), else: []

    %{
      counts: counts,
      rows: rows(state, offset, @limit),
      running: running,
      page: page,
      total_pages: total_pages,
      queue: Oban.check_queue(queue: :media_fetching)
    }
  end

  defp rows(state, offset, limit) do
    # Match Oban.Engines.Lite.fetch_jobs/3 for runnable jobs. Future jobs
    # aren't in that ordering until Oban makes them available.
    order =
      case state do
        "available" -> [:priority, :scheduled_at, :id]
        "executing" -> [:attempted_at, :id]
        _ -> [:scheduled_at, :id]
      end

    query =
      from(j in jobs(),
        join: t in Task,
        on: t.job_id == j.id,
        join: m in assoc(t, :media_item),
        join: s in assoc(m, :source),
        where: j.state == ^state,
        order_by: ^order,
        limit: ^limit,
        offset: ^offset,
        select: %{
          id: j.id,
          priority: j.priority,
          attempt: j.attempt,
          max_attempts: j.max_attempts,
          scheduled_at: j.scheduled_at,
          attempted_at: j.attempted_at,
          media_id: m.id,
          title: m.title,
          error: m.last_error,
          source: s.custom_name,
          source_id: s.id
        }
      )

    query
    |> Repo.all()
    |> Enum.with_index(offset + 1)
  end

  # Scope each mutation by worker and current state so a stale click
  # cannot cancel a download that has started or affect another queue.
  def change_job(action, id) do
    query = where(jobs(), [j], j.id == ^id)

    case action do
      "prioritize" ->
        {count, _} = Repo.update_all(where(query, state: "available"), set: [priority: 0])
        {:ok, count}

      "retry" ->
        Oban.retry_all_jobs(where(query, [j], j.state in ["scheduled", "retryable"]))

      "remove" ->
        Oban.cancel_all_jobs(where(query, [j], j.state != "executing"))
    end
  end

  defp jobs do
    from j in Oban.Job,
      where: j.queue == "media_fetching" and j.worker == @worker and j.state in @states,
      where: j.state != "available" or j.attempt < j.max_attempts
  end
end
