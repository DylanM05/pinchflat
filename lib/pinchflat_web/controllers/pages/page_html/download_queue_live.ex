defmodule Pinchflat.Pages.DownloadQueueLive do
  use PinchflatWeb, :live_view

  alias Pinchflat.Downloading.DownloadQueue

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
    socket |> assign(state: state) |> assign(DownloadQueue.snapshot(state, page))
  end
end
