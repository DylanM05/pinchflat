defmodule Pinchflat.Downloading.RetryBlockedWorker do
  @moduledoc "Retry blocked videos through the normal download queue, without overriding source settings."
  use Oban.Worker, queue: :default, unique: [period: :infinity, states: [:available, :executing, :retryable]]
  use Pinchflat.Media.MediaQuery

  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Tasks
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Downloading.MediaDownloadWorker

  def blocked(reason) do
    query = MediaQuery.new() |> MediaQuery.require_assoc(:media_profile) |> where(^MediaQuery.blocked())
    if reason == "all", do: query, else: where(query, [m], m.download_hold == ^reason)
  end

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"reason" => reason}}) do
    reason
    |> retryable()
    |> Media.stream_media_refs()
    |> Enum.each(&retry(&1.id, reason))
  end

  def retry(id, reason) do
    # Recheck inside the transaction in case an index, another retry or a
    # settings change happened after the dashboard or batch was loaded.
    Repo.transaction(fn ->
      item = %MediaItem{id: id}
      eligible = from m in retryable(reason), where: m.id == ^id, select: m.id
      claim = from m in MediaItem, where: m.id in subquery(eligible)

      with {1, _} <- Repo.update_all(claim, set: [download_hold: nil, last_error: nil]),
           [] <- Tasks.list_tasks_for(item, "MediaDownloadWorker", [:available, :scheduled, :retryable, :executing]),
           {:ok, _} <- MediaDownloadWorker.kickoff_with_task(item) do
        :queued
      else
        _ -> Repo.rollback(:not_queued)
      end
    end)
  end

  defp retryable(reason) do
    from [m, source, profile] in blocked(reason),
      where: source.enabled and source.download_media,
      where: is_nil(source.marked_for_deletion_at) and is_nil(profile.marked_for_deletion_at)
  end
end
