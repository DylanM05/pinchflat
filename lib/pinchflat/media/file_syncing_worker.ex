defmodule Pinchflat.Media.FileSyncingWorker do
  @moduledoc false

  use Oban.Worker,
    queue: :local_data,
    tags: ["sources", "local_data"]

  alias __MODULE__
  use Pinchflat.Media.MediaQuery

  alias Pinchflat.Media
  alias Pinchflat.Tasks
  alias Pinchflat.Media.FileSyncing

  @doc """
  Starts the source file syncing worker.

  Returns {:ok, %Task{}} | {:error, %Ecto.Changeset{}}
  """
  def kickoff_with_task(source, opts \\ []) do
    %{id: source.id}
    |> FileSyncingWorker.new(opts)
    |> Tasks.create_job_with_task(source)
  end

  @doc """
  Syncs file presence for a source in bounded batches.

  Returns :ok
  """
  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"id" => source_id}}) do
    MediaQuery.new()
    |> where(^MediaQuery.for_source(source_id))
    |> Media.stream_media_batches()
    |> Enum.each(&FileSyncing.sync_file_presence_on_disk/1)
  end
end
