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

  def render(%{records: [], media_state: state} = assigns) when state != "blocked" do
    ~H"""
    <div id={"history-#{@media_state}"} phx-hook="RefreshVisible" class="mb-4 flex items-center">
      <.icon_button icon_name="hero-arrow-path" class="h-10 w-10" phx-click="reload_page" />
      <p class="ml-2">Nothing Here!</p>
    </div>
    """
  end

  def render(assigns) do
    ~H"""
    <div id={"history-#{@media_state}"} phx-hook="RefreshVisible">
      <div class="mb-4 flex flex-wrap gap-3 items-center">
        <.icon_button icon_name="hero-arrow-path" class="h-10 w-10" phx-click="reload_page" tooltip="Refresh" />
        <span class="ml-2">
          Showing <.localized_number number={length(@records)} /> of <.localized_number number={@total_record_count} />
        </span>
        <form :if={@media_state == "blocked"} phx-change="filter" class="flex items-center gap-3">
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
            class="underline text-white"
            data-confirm="Retry eligible videos across all pages? Disabled sources and queued videos will be skipped."
          >
            Retry all matching
          </button>
        </form>
      </div>
      <p :if={@notice} role="status" class="mb-3 text-sm">{@notice}</p>
      <p :if={@records == []} class="my-4">No blocked videos in this view.</p>
      <div :if={@records != []} class="max-w-full overflow-x-auto">
        <.table rows={@records} table_class="text-white">
          <:col :let={media_item} label="Title" class="max-w-xs">
            <section class="flex items-center space-x-1">
              <.download_error_link
                :if={media_item.last_error && @media_state != "blocked" && !upcoming?(media_item)}
                message={media_item.last_error}
                href={~p"/sources/#{media_item.source_id}/media/#{media_item.id}"}
              />
              <span class="truncate">
                <.subtle_link href={~p"/sources/#{media_item.source_id}/media/#{media_item.id}"}>
                  {media_item.title}
                </.subtle_link>
              </span>
            </section>
          </:col>
          <:col :let={media_item} label="Upload Date">
            {DateTime.to_date(media_item.uploaded_at)}
          </:col>
          <:col :let={media_item} :if={@media_state != "blocked"} label="Indexed At">
            {format_datetime(media_item.inserted_at)}
          </:col>
          <:col :let={media_item} :if={@media_state == "blocked"} label="Reason">
            {hold_label(media_item.download_hold)}
          </:col>
          <:col :let={media_item} :if={@media_state == "pending"} label="Status">
            {pending_status(media_item, media_item.source, @states)}
          </:col>
          <:col :let={media_item} :if={@media_state == "downloaded"} label="Downloaded At">
            {format_datetime(media_item.media_downloaded_at)}
          </:col>
          <:col :let={media_item} label="Source" class="truncate max-w-xs">
            <.subtle_link href={~p"/sources/#{media_item.source_id}"}>
              {media_item.source.custom_name}
            </.subtle_link>
          </:col>
          <:col :let={item} :if={@media_state == "blocked"} label="">
            <button
              :if={item.source.enabled && item.source.download_media}
              phx-click="retry"
              phx-value-id={item.id}
              class="underline"
            >
              Retry
            </button>
            <span :if={!item.source.enabled || !item.source.download_media} class="text-sm text-bodydark">
              Downloads off
            </span>
          </:col>
        </.table>
      </div>
      <section :if={@total_pages > 1} class="flex justify-center mt-5">
        <.live_pagination_controls page_number={@page} total_pages={@total_pages} />
      </section>
    </div>
    """
  end

  def mount(_params, session, socket) do
    page = 1
    base_query = generate_base_query(session["media_state"])
    pagination_attrs = fetch_pagination_attributes(base_query, page)

    socket =
      assign(socket,
        notice: nil,
        reason: "all",
        reasons: @reasons,
        base_query: base_query,
        media_state: session["media_state"]
      )

    {:ok, assign_media_page(socket, pagination_attrs)}
  end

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

    handle_event("reload_page", %{}, assign(socket, notice: notice))
  end

  def handle_event("retry_all", _, %{assigns: %{media_state: "blocked"} = assigns} = socket) do
    notice =
      case Oban.insert(RetryBlockedWorker.new(%{reason: assigns.reason})) do
        {:ok, %{conflict?: true}} -> "A retry is already in progress."
        {:ok, _} -> "Retry requested. Follow progress in Download Queue."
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
    |> order_by(desc: :id)
  end

  defp format_datetime(nil), do: ""

  defp format_datetime(datetime) do
    TextComponents.datetime_in_zone(%{datetime: datetime, format: "%Y-%m-%d %H:%M"})
  end
end
