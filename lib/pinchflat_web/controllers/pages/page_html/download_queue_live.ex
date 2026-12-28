defmodule Pinchflat.Pages.DownloadQueueLive do
  use PinchflatWeb, :live_view

  alias Pinchflat.Downloading.DownloadQueue
  alias Pinchflat.Downloading.Progress

  @filters [{"available", "Up next"}, {"executing", "Running"}, {"retryable", "Retrying"}, {"scheduled", "Scheduled"}]

  def mount(_params, _session, socket) do
    {:ok, socket |> assign(filters: @filters, message: nil) |> refresh("available", 1)}
  end

  def handle_event("filter", %{"state" => state}, socket) when state in ~w(available executing retryable scheduled) do
    {:noreply, socket |> assign(message: nil) |> refresh(state, 1)}
  end

  def handle_event("page_change", %{"direction" => direction}, socket) do
    page = socket.assigns.page + if(direction == "inc", do: 1, else: -1)
    {:noreply, refresh(socket, socket.assigns.state, page)}
  end

  def handle_event("reload_page", _, socket), do: {:noreply, refresh(socket)}

  def handle_event(action, _, socket) when action in ["pause", "resume"] do
    if Oban.check_queue(queue: :media_fetching) do
      case action do
        "pause" -> Oban.pause_queue(queue: :media_fetching, local_only: true)
        "resume" -> Oban.resume_queue(queue: :media_fetching, local_only: true)
      end
    end

    # Oban applies the queue signal asynchronously.
    Process.send_after(self(), :refresh, 250)
    {:noreply, assign(socket, message: nil)}
  end

  def handle_event(action, %{"id" => id}, socket) when action in ["prioritize", "retry", "remove"] do
    message =
      with {job_id, ""} when job_id > 0 and job_id <= 9_223_372_036_854_775_807 <- Integer.parse(id),
           {:ok, 1} <- DownloadQueue.change_job(action, job_id) do
        case action do
          "prioritize" -> "Moved to the highest priority."
          "retry" -> "Returned to Up next."
          "remove" -> "Removed from this queue. Indexing can add it again."
        end
      else
        _ -> "Job no longer available. Queue refreshed."
      end

    {:noreply, socket |> assign(message: message) |> refresh()}
  end

  def handle_info(:refresh, socket), do: {:noreply, refresh(socket)}

  defp refresh(socket), do: refresh(socket, socket.assigns.state, socket.assigns.page)

  defp refresh(socket, state, page) do
    snapshot = DownloadQueue.snapshot(state, page)

    progress =
      for {job, _} <- snapshot.rows, state == "executing", into: %{} do
        {job.id, Progress.get(job.id)}
      end

    socket |> assign(state: state, progress: progress) |> assign(snapshot)
  end

  def stream_progress(assigns) do
    total = assigns.data.total
    percent = if is_integer(total) and total > 0, do: min(div(assigns.data.downloaded * 100, total), 100)
    assigns = assign(assigns, :percent, percent)

    ~H"""
    <div class="min-w-48 text-sm tabular-nums">
      <div class="flex justify-between gap-3">
        <span>
          <.readable_filesize byte_size={@data.downloaded} />
          <span :if={@percent}>/ <.readable_filesize byte_size={@data.total} /></span>
          <span :if={!@percent}> downloaded</span>
        </span>
        <span :if={@percent}>{@percent}%</span>
      </div>
      <progress
        :if={@percent}
        aria-label={"Stream progress for #{@title}"}
        class="my-1 block h-2 w-full accent-secondary"
        max="100"
        value={@percent}
      />
      <div class="flex justify-between gap-3 text-bodydark">
        <span :if={@data.speed}><.readable_filesize byte_size={round(@data.speed)} />/s</span>
        <span :if={@data.eta}>ETA {eta(@data.eta)}</span>
      </div>
    </div>
    """
  end

  defp eta(s) when s >= 3600, do: "#{div(s, 3600)}h #{div(rem(s, 3600), 60)}m"
  defp eta(s) when s >= 60, do: "#{div(s, 60)}m #{rem(s, 60)}s"
  defp eta(s), do: "#{s}s"
end
