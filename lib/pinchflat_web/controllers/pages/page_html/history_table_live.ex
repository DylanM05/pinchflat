defmodule Pinchflat.Pages.HistoryTableLive do
  use PinchflatWeb, :live_view
  use Pinchflat.Media.MediaQuery

  alias Pinchflat.Repo
  import PinchflatWeb.Helpers.PaginationHelpers, only: [assign_media_page: 2]
  alias Pinchflat.Downloading.RetryBlockedWorker
  alias Pinchflat.Utils.NumberUtils
  alias PinchflatWeb.CustomComponents.TextComponents

  @limit 5
  @reasons ~w(verification membership sign_in unavailable)a

  def render(assigns) do
    ~H"""
    <div id={"history-#{@media_state}"} phx-hook="RefreshVisible">
      <h2 :if={@media_state == "downloaded"} class="pb-3 text-lg font-semibold text-white">Recently downloaded</h2>
      <form
        :if={@media_state == "blocked"}
        phx-change="filter"
        class="flex flex-wrap items-center justify-between gap-3 pb-4"
      >
        <select name="reason" aria-label="Blocked reason" class="rounded bg-form-input text-white text-sm">
          <option value="all">All reasons</option>
          <option :for={reason <- @reasons} value={reason} selected={@reason == to_string(reason)}>
            {hold_label(reason)}
          </option>
        </select>
        <button
          :if={@total_record_count > 0}
          type="button"
          phx-click="retry_all"
          class="rounded border border-strokedark px-3 py-2 text-sm text-white"
          data-confirm="Retry eligible videos across all pages? Disabled sources and queued videos will be skipped."
        >
          Retry all matching ({@total_record_count})
        </button>
      </form>
      <p :if={@notice} role="status" class="mb-3 text-sm">{@notice}</p>
      <p :if={@records == []} class="py-4">
        {if @media_state == "blocked", do: "No videos need attention here.", else: "No videos here yet."}
      </p>
      <div
        :for={item <- @records}
        id={"video-#{item.id}"}
        class="flex items-center gap-3 border-t border-strokedark py-3 text-sm"
      >
        <span
          aria-hidden="true"
          class="hidden h-9 w-9 shrink-0 items-center justify-center rounded-full bg-meta-4 font-bold text-blue-300 sm:flex"
        >
          {String.first(item.source.custom_name)}
        </span>
        <div class="min-w-0 flex-1">
          <.link
            href={~p"/sources/#{item.source_id}/media/#{item.id}"}
            class="block truncate font-semibold text-white hover:underline"
            title={item.title}
          >
            {item.title}
          </.link>
          <.link href={~p"/sources/#{item.source_id}"} class="hover:underline">{item.source.custom_name}</.link>
          <span :if={@media_state == "downloaded" && item.media_size_bytes}>
            · <.readable_filesize byte_size={item.media_size_bytes} />
          </span>
          <span :if={@media_state == "blocked"} class="block text-amber-400 sm:inline">
            · {hold_label(item.download_hold)}
          </span>
        </div>
        <span :if={@media_state == "downloaded"}>{format_datetime(item.media_downloaded_at)}</span>
        <span :if={@media_state == "pending"}>{pending_status(item, item.source, @states)}</span>
        <button :if={@media_state == "blocked"} phx-click="review" phx-value-id={item.id} class="text-white hover:underline">
          Review
        </button>
      </div>
      <.modal
        :for={item <- Enum.filter(@records, &(&1.id == @review))}
        id={"review-#{item.id}"}
        show
        on_cancel={JS.push("close")}
      >
        <h2 id={"review-#{item.id}-title"} class="text-xl text-white">{item.title}</h2>
        <p class="mb-5">{item.source.custom_name}</p>
        <p class="text-amber-400">{hold_label(item.download_hold)}</p>
        <p id={"review-#{item.id}-description"}>{guidance(item.download_hold)}</p>
        <div class="mt-5 flex flex-wrap items-center justify-end gap-4 text-white">
          <.link href={~p"/sources/#{item.source_id}/edit"} class="underline">Edit source</.link>
          <button
            :if={item.source.enabled && item.source.download_media}
            phx-click="retry"
            phx-value-id={item.id}
            class="rounded bg-primary px-4 py-2"
          >
            Retry download
          </button>
          <span :if={!item.source.enabled || !item.source.download_media}>Downloads off</span>
        </div>
      </.modal>
      <section :if={@total_pages > 1} class="flex justify-center mt-5">
        <.live_pagination_controls page_number={@page} total_pages={@total_pages} />
      </section>
    </div>
    """
  end

  defp guidance(:membership), do: "Check your membership or skip members-only videos in source settings."
  defp guidance(:unavailable), do: "Open the video to check whether it is still available before retrying."
  defp guidance(_), do: "Check your YouTube login on Sources and enable cookies for this source before retrying."

  def mount(_params, session, socket) do
    page = 1
    base_query = generate_base_query(session["media_state"])
    pagination_attrs = fetch_pagination_attributes(base_query, page)

    socket =
      assign(socket,
        review: nil,
        notice: nil,
        reason: "all",
        reasons: @reasons,
        base_query: base_query,
        media_state: session["media_state"]
      )

    {:ok, assign_media_page(socket, pagination_attrs)}
  end

  def handle_event("review", %{"id" => id}, %{assigns: %{media_state: "blocked"}} = socket) do
    item = Enum.find(socket.assigns.records, &(to_string(&1.id) == id))
    {:noreply, assign(socket, review: item && item.id)}
  end

  def handle_event("close", _, socket), do: {:noreply, assign(socket, review: nil)}

  def handle_event("filter", %{"reason" => reason}, %{assigns: %{media_state: "blocked"}} = socket)
      when reason in ~w(all verification membership sign_in unavailable) do
    query = RetryBlockedWorker.blocked(reason) |> order_by(desc: :id)
    socket = assign(socket, base_query: query, reason: reason, notice: nil)
    {:noreply, assign(socket, fetch_pagination_attributes(query, 1))}
  end

  def handle_event("retry", %{"id" => id}, %{assigns: %{media_state: "blocked"} = assigns} = socket) do
    notice =
      with %{id: item_id} <- Enum.find(assigns.records, &(to_string(&1.id) == id)),
           {:ok, :queued} <- RetryBlockedWorker.retry(item_id, assigns.reason) do
        "Added to the download queue."
      else
        _ -> "Already queued or no longer eligible."
      end

    handle_event("reload_page", %{}, assign(socket, notice: notice, review: nil))
  end

  def handle_event("retry_all", _, %{assigns: %{media_state: "blocked"} = assigns} = socket) do
    notice =
      case Oban.insert(RetryBlockedWorker.new(%{reason: assigns.reason})) do
        {:ok, %{conflict?: true}} -> "A retry is already in progress."
        {:ok, _} -> "Retry requested. Follow progress in the queue."
        {:error, _} -> "Could not start the retry. Try again later."
      end

    {:noreply, assign(socket, notice: notice)}
  end

  def handle_event("page_change", %{"direction" => direction}, %{assigns: assigns} = socket) do
    direction = if direction == "inc", do: 1, else: -1
    new_page = assigns.page + direction
    new_assigns = fetch_pagination_attributes(assigns.base_query, new_page)

    {:noreply, assign_media_page(socket, new_assigns)}
  end

  def handle_event("reload_page", _params, %{assigns: assigns} = socket) do
    new_assigns = fetch_pagination_attributes(assigns.base_query, assigns.page)

    {:noreply, assign_media_page(socket, new_assigns)}
  end

  defp fetch_pagination_attributes(base_query, page) do
    total_record_count = Repo.aggregate(base_query, :count, :id)
    total_pages = max(ceil(total_record_count / @limit), 1)
    page = NumberUtils.clamp(page, 1, total_pages)
    records = fetch_records(base_query, page)

    %{page: page, total_pages: total_pages, records: records, total_record_count: total_record_count}
  end

  defp fetch_records(base_query, page) do
    offset = (page - 1) * @limit

    base_query
    |> limit(^@limit)
    |> offset(^offset)
    |> Repo.all()
    |> Repo.preload(:source)
  end

  defp generate_base_query("blocked"), do: RetryBlockedWorker.blocked("all") |> order_by(desc: :id)

  defp generate_base_query("pending") do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^MediaQuery.pending())
    |> order_by(desc: :id)
  end

  defp generate_base_query("downloaded") do
    MediaQuery.new()
    |> MediaQuery.require_assoc(:media_profile)
    |> where(^dynamic(^MediaQuery.downloaded()))
    |> order_by(desc: :media_downloaded_at, desc: :id)
  end

  defp format_datetime(nil), do: ""

  defp format_datetime(datetime) do
    TextComponents.datetime_in_zone(%{datetime: datetime, format: "%Y-%m-%d %H:%M"})
  end
end
