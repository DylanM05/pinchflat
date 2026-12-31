defmodule Pinchflat.Downloading.MediaDownloadWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :media_fetching,
    priority: 5,
    unique: [keys: [:id], period: :infinity, states: [:available, :scheduled, :retryable, :executing]],
    tags: ["media_item", "media_fetching", "show_in_dashboard"]

  require Logger
  import Ecto.Query, only: [from: 2]

  alias __MODULE__
  alias Pinchflat.Tasks
  alias Pinchflat.Repo
  alias Pinchflat.Media
  alias Pinchflat.Media.FileSyncing
  alias Pinchflat.Downloading.DiskGuard
  alias Pinchflat.Downloading.Progress
  alias Pinchflat.Downloading.MediaDownloader
  alias Pinchflat.YtDlp.DownloadError

  alias Pinchflat.Lifecycle.UserScripts.CommandRunner, as: UserScriptRunner

  @doc """
  Starts the media_item media download worker and creates a task for the media_item.

  Returns {:ok, %Task{}} | {:error, :duplicate_job} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_with_task(media_item, job_args \\ %{}, job_opts \\ []) do
    job = MediaDownloadWorker.new(Map.merge(%{id: media_item.id}, job_args), job_opts)
    nested = Repo.in_transaction?()

    # Oban Lite checks uniqueness before inserting. Reserve the SQLite writer
    # before that lookup and commit the job and its dashboard task together.
    enqueue = fn ->
      job = if nested, do: job, else: skip_unique_check_on_miss(job)

      case Tasks.create_job_with_task(job, media_item) do
        {:ok, task} -> task
        {:error, :duplicate_job} -> :duplicate_job
        {:error, reason} -> Repo.rollback(reason)
      end
    end

    # A duplicate is a normal outcome, even inside a caller's transaction.
    case Repo.transaction(enqueue, mode: :immediate) do
      {:ok, :duplicate_job} -> {:error, :duplicate_job}
      result -> result
    end
  end

  # Lite's keyed JSON lookup scans the queue. Only bypass it when the index
  # rules out a conflict under our writer lock. Oban still resolves every hit.
  @download_unique %{
    fields: [:args, :queue, :worker],
    keys: [:id],
    period: :infinity,
    states: [:available, :scheduled, :retryable, :executing],
    timestamp: :inserted_at
  }

  defp skip_unique_check_on_miss(%{valid?: true, changes: changes} = job) do
    with %{unique: @download_unique, args: %{id: id} = args, worker: worker, queue: queue} <- changes,
         true <- id in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
         true <- Enum.all?(Map.keys(args), &is_atom/1),
         false <- Map.has_key?(changes, :replace),
         false <- active_candidate?(id, worker, queue) do
      Ecto.Changeset.delete_change(job, :unique)
    else
      _ -> job
    end
  end

  defp skip_unique_check_on_miss(job), do: job

  defp active_candidate?(id, worker, queue) do
    # SQLite needs the literal predicate to use the partial index.
    query =
      from j in Oban.Job,
        where: j.worker == ^worker and j.queue == ^queue,
        where: fragment("? IN ('available','scheduled','retryable','executing')", j.state),
        where: fragment("json_extract(?, '$.id') = ?", j.args, ^id)

    Repo.exists?(query)
  end

  @doc """
  For a given media item, download the media alongside any options.
  Does not download media if its source is set to not download media
  (unless forced).

  Options:
    - `force`: force download even if the source is set to not download media. Fully
      re-downloads media, including the video
    - `repair`: fetch sidecars for an existing video without downloading the video again
    - `quality_upgrade?`: re-downloads media, including the video. Does not force download
      if the source is set to not download media

  Returns :ok | {:error, any, ...any}
  """
  @impl Oban.Worker
  def perform(%Oban.Job{id: job_id, args: %{"id" => media_item_id} = args}) do
    DiskGuard.with_space(job_id, fn -> perform_download(job_id, media_item_id, args) end)
  end

  defp perform_download(job_id, media_item_id, args) do
    should_force = Map.get(args, "force", false)
    is_quality_upgrade = Map.get(args, "quality_upgrade?", false)

    media_item = fetch_and_run_prevent_download_user_script(media_item_id)

    repair = Map.get(args, "repair", false)

    if should_download_media?(media_item, should_force, is_quality_upgrade || repair) &&
         (!repair || (media_item.media_filepath && File.regular?(media_item.media_filepath))) do
      Progress.track(job_id, fn ->
        download_media_and_schedule_jobs(media_item, is_quality_upgrade, should_force, repair)
      end)
    else
      :ok
    end
  rescue
    Ecto.NoResultsError -> Logger.info("#{__MODULE__} discarded: media item #{media_item_id} not found")
    Ecto.StaleEntryError -> Logger.info("#{__MODULE__} discarded: media item #{media_item_id} stale")
  end

  # Repairs and upgrades target existing files, so they bypass the pending check.
  defp should_download_media?(media_item, should_force, true) do
    source = media_item.source
    excluded = source.skip_members_only && media_item.availability == "subscriber_only"
    (source.download_media && !media_item.prevent_download && !excluded) || should_force
  end

  defp should_download_media?(media_item, should_force, false) do
    source = media_item.source
    is_pending = Media.pending_download?(media_item)

    (is_pending && source.download_media && !media_item.prevent_download) || should_force
  end

  # If a user script exists and, when run, returns a non-zero exit code, prevent this and all future downloads
  # of the media item.
  defp fetch_and_run_prevent_download_user_script(media_item_id) do
    media_item = Media.get_media_item!(media_item_id)

    {:ok, media_item} =
      case run_user_script(:media_pre_download, media_item) do
        {:ok, _, exit_code} when exit_code != 0 -> Media.update_media_item(media_item, %{prevent_download: true})
        _ -> {:ok, media_item}
      end

    Repo.preload(media_item, :source)
  end

  defp download_media_and_schedule_jobs(media_item, is_quality_upgrade, should_force, repair) do
    overwrite_behaviour = if should_force || is_quality_upgrade, do: :force_overwrites, else: :no_force_overwrites
    override_opts = [overwrite_behaviour: overwrite_behaviour, force: should_force, repair: repair]

    case MediaDownloader.download_for_media_item(media_item, override_opts) do
      {:ok, _} when repair ->
        :ok

      {:ok, downloaded_media_item} ->
        {:ok, updated_media_item} =
          Media.update_media_item(downloaded_media_item, %{
            media_size_bytes: compute_media_filesize(downloaded_media_item),
            media_redownloaded_at: get_redownloaded_at(is_quality_upgrade)
          })

        :ok = FileSyncing.delete_outdated_files(media_item, updated_media_item)
        run_user_script(:media_downloaded, updated_media_item)

        :ok

      {:skipped, :members_only} ->
        :ok

      {:recovered, _media_item, _message} ->
        {:error, :retry}

      {:error, :unsuitable_for_download, _message} ->
        {:ok, :non_retry}

      {:error, _error_atom, message} ->
        action_on_error(message)
    end
  end

  defp compute_media_filesize(media_item) do
    case File.stat(media_item.media_filepath) do
      {:ok, %{size: size}} -> size
      _ -> nil
    end
  end

  defp get_redownloaded_at(true), do: DateTime.utc_now()
  defp get_redownloaded_at(_), do: nil

  defp action_on_error(message) do
    if reason = DownloadError.hold(to_string(message)) do
      Pinchflat.Lifecycle.Notifications.VerificationWorker.notify(reason)
      Logger.error("yt-dlp download will not be retried: #{inspect(message)}")

      {:ok, :non_retry}
    else
      {:error, :download_failed}
    end
  end

  # NOTE: I like this pattern of using the default value so that I don't have to
  # define it in config.exs (and friends). Consider using this elsewhere.
  defp run_user_script(event, media_item) do
    runner = Application.get_env(:pinchflat, :user_script_runner, UserScriptRunner)

    runner.run(event, media_item)
  end
end
