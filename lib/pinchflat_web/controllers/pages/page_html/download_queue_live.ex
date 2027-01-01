defmodule Pinchflat.Pages.DownloadQueueLive do
  use PinchflatWeb, :live_view

  alias Pinchflat.Downloading.DiskGuard
  alias Pinchflat.Downloading.DownloadQueue
  alias Pinchflat.Downloading.Progress

  @filters [{"available", "Up next"}, {"retryable", "Retrying"}, {"scheduled", "Scheduled"}]

  def mount(_params, _session, socket) do
    {:ok, socket |> assign(filters: @filters, message: nil, detail: nil) |> refresh("available", 1)}
  end

  def handle_event("filter", %{"state" => state}, socket) when state in ~w(available retryable scheduled) do
    {:noreply, socket |> assign(message: nil) |> refresh(state, 1)}
  end

  def handle_event("page_change", %{"direction" => direction}, socket) do
    page = socket.assigns.page + if(direction == "inc", do: 1, else: -1)
    {:noreply, refresh(socket, socket.assigns.state, page)}
  end

  def handle_event("details", %{"id" => id}, socket), do: {:noreply, assign(socket, detail: id)}
  def handle_event("close", _, socket), do: {:noreply, assign(socket, detail: nil)}

  def handle_event("reload_page", _, socket), do: {:noreply, refresh(socket)}

  def handle_event(action, _, socket) when action in ["pause", "resume"] do
    if Oban.check_queue(queue: :media_fetching) do
      DiskGuard.manual(action == "pause")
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

    {:noreply, socket |> assign(message: message, detail: nil) |> refresh()}
  end

  def handle_info(:refresh, socket), do: {:noreply, refresh(socket)}

  defp refresh(socket), do: refresh(socket, socket.assigns.state, socket.assigns.page)

  defp refresh(socket, state, page) do
    snapshot = DownloadQueue.snapshot(state, page)

    {manual, disk} = DiskGuard.status() || {snapshot.queue && snapshot.queue.paused, false}
    progress = Map.new(snapshot.running, fn {job, _} -> {job.id, sample(Progress.get(job.id), disk)} end)

    speed =
      for {_, %{status: :downloading, speed: rate}} <- progress, is_number(rate), reduce: 0 do
        sum -> sum + round(rate)
      end

    socket |> assign(state: state, progress: progress, speed: speed, manual: manual, disk: disk) |> assign(snapshot)
  end

  defp sample(%{} = data, true), do: Map.merge(data, %{status: :paused, speed: nil, eta: nil})

  defp sample(%{status: :downloading} = data, false) do
    idle = System.monotonic_time(:second) - data.changed_at
    if idle >= 120, do: Map.merge(data, %{status: :waiting, speed: nil, eta: nil, minutes: div(idle, 60)}), else: data
  end

  defp sample(data, _), do: data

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
        class={["my-1 block h-2 w-full", if(@data.status == :waiting, do: "accent-amber-400", else: "accent-teal-400")]}
        max="100"
        value={@percent}
      />
      <div class="flex justify-between gap-3 text-bodydark">
        <span :if={@data.status == :waiting} class="text-amber-400">No new bytes for {@data.minutes} min</span>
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
