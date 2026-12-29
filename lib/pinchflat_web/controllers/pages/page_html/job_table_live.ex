defmodule Pinchflat.Pages.JobTableLive do
  use PinchflatWeb, :live_view
  use Pinchflat.Tasks.TasksQuery

  alias Pinchflat.Repo
  alias Pinchflat.Downloading.RetryBlockedWorker
  alias Pinchflat.Tasks.Task
  alias PinchflatWeb.CustomComponents.TextComponents

  def render(assigns) do
    ~H"""
    <div>
      <div :for={task <- @tasks} class="mt-2 flex items-center gap-2 rounded-lg bg-boxdark px-4 py-3 text-sm">
        <.icon name="hero-arrow-path" class="h-4 w-4 shrink-0" />
        <span>{worker_to_task_name(task.job.worker)}</span>
        <.link href={task_to_link(task)} class="min-w-0 truncate text-white hover:underline">
          {task_to_record_name(task)}
        </.link>
        <span class="ml-auto hidden sm:inline">Started {format_datetime(task.job.attempted_at)}</span>
      </div>
    </div>
    """
  end

  def mount(_params, _session, socket) do
    if connected?(socket), do: PinchflatWeb.Endpoint.subscribe("job:state")

    {:ok, assign(socket, tasks: get_tasks())}
  end

  def handle_info(%{topic: "job:state", event: "change"}, socket) do
    if socket.assigns[:refresh_pending] do
      {:noreply, socket}
    else
      Process.send_after(self(), :refresh, 1_000)
      {:noreply, assign(socket, refresh_pending: true)}
    end
  end

  def handle_info(:refresh, socket) do
    count = Repo.aggregate(RetryBlockedWorker.blocked("all"), :count, :id)
    socket = assign(socket, tasks: get_tasks(), refresh_pending: false)
    {:noreply, push_event(socket, "attention", %{count: count})}
  end

  defp get_tasks do
    TasksQuery.new()
    |> TasksQuery.join_job()
    |> where(^TasksQuery.in_state("executing"))
    |> where(^TasksQuery.has_tag("show_in_dashboard"))
    |> where([_, j], j.worker != ^Oban.Worker.to_string(Pinchflat.Downloading.MediaDownloadWorker))
    |> order_by([t, j], desc: j.attempted_at)
    |> Repo.all()
    |> Repo.preload([:media_item, :source])
  end

  defp worker_to_task_name(worker) do
    final_module_part =
      worker
      |> String.split(".")
      |> Enum.at(-1)

    map_worker_to_task_name(final_module_part)
  end

  defp map_worker_to_task_name("FastIndexingWorker"), do: "Checking feed for"
  defp map_worker_to_task_name("MediaCollectionIndexingWorker"), do: "Indexing"
  defp map_worker_to_task_name("MediaQualityUpgradeWorker"), do: "Checking quality for"
  defp map_worker_to_task_name("SourceMetadataStorageWorker"), do: "Fetching metadata for"
  defp map_worker_to_task_name(other), do: other <> " (Report to Devs)"

  defp task_to_record_name(%Task{} = task) do
    case task do
      %Task{source: source} when source != nil -> source.custom_name
      %Task{media_item: mi} when mi != nil -> mi.title
      _ -> "Unknown Record"
    end
  end

  defp task_to_link(%Task{} = task) do
    case task do
      %Task{source: source} when source != nil -> ~p"/sources/#{source.id}"
      %Task{media_item: mi} when mi != nil -> ~p"/sources/#{mi.source_id}/media/#{mi}"
      _ -> "#"
    end
  end

  defp format_datetime(nil), do: ""

  defp format_datetime(datetime) do
    TextComponents.datetime_in_zone(%{datetime: datetime, format: "%Y-%m-%d %H:%M"})
  end
end
