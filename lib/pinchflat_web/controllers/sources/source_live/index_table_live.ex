defmodule PinchflatWeb.Sources.SourceLive.IndexTableLive do
  use PinchflatWeb, :live_view
  use Pinchflat.Media.MediaQuery
  use Pinchflat.Sources.SourcesQuery

  import PinchflatWeb.Helpers.SortingHelpers
  import PinchflatWeb.Helpers.PaginationHelpers

  alias Pinchflat.Repo
  alias Pinchflat.Sources.Source
  alias Pinchflat.Sources.BulkEdit
  alias Pinchflat.Media.MediaItem
  alias PinchflatWeb.Sources.SourceHTML

  def mount(_params, session, socket) do
    limit = session["results_per_page"]

    initial_params =
      Map.merge(
        %{
          sort_key: session["initial_sort_key"],
          sort_direction: session["initial_sort_direction"]
        },
        get_pagination_attributes(SourcesQuery.visible(""), 1, limit)
      )

    socket
    |> assign(initial_params)
    |> assign(search: "", step: nil, selection: nil, changes: %{}, message: nil)
    |> set_sources()
    |> then(&{:ok, &1})
  end

  def handle_event("search", %{"search" => value}, socket) do
    search = String.trim(value)
    pagination = get_pagination_attributes(SourcesQuery.visible(search), 1, socket.assigns.limit)

    socket
    |> select_sources(%{})
    |> assign(search: search)
    |> assign(pagination)
    |> set_sources()
    |> then(&{:noreply, &1})
  end

  def handle_event("page_change", %{"direction" => direction}, %{assigns: assigns} = socket) do
    new_page = update_page_number(assigns.page, direction, assigns.total_pages)

    socket
    |> assign(get_pagination_attributes(SourcesQuery.visible(assigns.search), new_page, assigns.limit))
    |> set_sources()
    |> then(&{:noreply, &1})
  end

  def handle_event("sort_update", %{"sort_key" => sort_key}, %{assigns: assigns} = socket) do
    new_sort_key = String.to_existing_atom(sort_key)

    new_params = %{
      sort_key: new_sort_key,
      sort_direction: get_sort_direction(assigns.sort_key, new_sort_key, assigns.sort_direction)
    }

    socket
    |> assign(new_params)
    |> set_sources()
    |> then(&{:noreply, &1})
  end

  def handle_event("clear", _, socket), do: {:noreply, select_sources(socket, %{})}

  def handle_event("select_all", _, %{assigns: assigns} = socket) do
    all? = map_size(assigns.selection || %{}) == assigns.total_record_count
    {:noreply, select_sources(socket, if(all?, do: %{}, else: BulkEdit.select_all(assigns.search)))}
  end

  def handle_event("select_source", %{"id" => id}, socket) do
    selected = socket.assigns.selection || %{}

    selection =
      case Enum.find(socket.assigns.sources, &(to_string(&1.id) == id)) do
        nil -> selected
        source when is_map_key(selected, source.id) -> Map.delete(selected, source.id)
        source -> Map.put(selected, source.id, source)
      end

    {:noreply, select_sources(socket, selection)}
  end

  def handle_event("edit", _, %{assigns: %{selection: selection}} = socket) when is_map(selection) do
    {:noreply, assign(socket, step: :edit)}
  end

  def handle_event("cancel", _, socket), do: {:noreply, assign(socket, changes: %{}, step: nil)}

  def handle_event("bulk_change", %{"settings" => changes}, socket) do
    {:noreply, assign(socket, changes: changes, step: :edit)}
  end

  def handle_event("review", %{"settings" => changes}, socket) do
    if has_edits?(socket.assigns.selection, changes) do
      {:noreply, assign(socket, step: :review, changes: changes)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("bulk_save", _, %{assigns: %{step: :review} = assigns} = socket) do
    message =
      case BulkEdit.update(assigns.selection, assigns.changes, assigns.search) do
        {:ok, :ok} -> "Source settings saved."
        {:error, :stale} -> "Source list changed. Select sources again."
        {:error, :invalid} -> "Choose at least one valid setting. Nothing was changed."
      end

    {:noreply, socket |> select_sources(%{}) |> assign(message: message) |> set_sources()}
  end

  def handle_event("bulk_save", _, socket), do: {:noreply, socket}

  defp select_sources(socket, selected) do
    assign(socket, selection: if(selected == %{}, do: nil, else: selected), changes: %{}, step: nil, message: nil)
  end

  defp settings do
    yes_no = [{"Yes", "true"}, {"No", "false"}]

    [
      {:cookie_behaviour, "Cookie behaviour", SourceHTML.friendly_cookie_behaviours()},
      {:skip_members_only, "Skip members-only videos", yes_no},
      {:download_media, "Download media", yes_no},
      {:enabled, "Source enabled", yes_no}
    ]
  end

  defp has_edits?(selection, changes),
    do: Enum.any?(selection || %{}, fn {_, source} -> diff(source, changes) != [] end)

  defp diff(source, changes) do
    for {field, label, options} <- settings(),
        {to, value} <- options,
        to_string(value) == changes[to_string(field)],
        to_string(Map.fetch!(source, field)) != to_string(value) do
      {label, current(options, Map.fetch!(source, field)), to}
    end
  end

  defp current(options, value),
    do: Enum.find_value(options, fn {label, v} -> if to_string(v) == to_string(value), do: label end)

  defp prompt(selection, field, options) do
    case Enum.uniq_by(Map.values(selection), &Map.fetch!(&1, field)) do
      [source] -> "Keep unchanged · #{current(options, Map.fetch!(source, field))}"
      _ -> "Mixed · keep each value"
    end
  end

  defp sort_attr(:cookie_behaviour), do: dynamic([s], s.cookie_behaviour)
  defp sort_attr(:download_media), do: dynamic([s], s.download_media)
  defp sort_attr(:media_profile_name), do: dynamic([s, mp], fragment("? COLLATE NOCASE", mp.name))
  defp sort_attr(:custom_name), do: dynamic([s], fragment("? COLLATE NOCASE", s.custom_name))
  defp sort_attr(:enabled), do: dynamic([s], s.enabled)

  defp frequency(%{fast_index: true}), do: "Every #{Source.fast_index_frequency()} min"
  defp frequency(%{index_frequency_minutes: minutes}) when minutes <= 0, do: "Once"
  defp frequency(%{index_frequency_minutes: 1440}), do: "Daily"
  defp frequency(%{index_frequency_minutes: 10_080}), do: "Weekly"
  defp frequency(%{index_frequency_minutes: 43_200}), do: "Monthly"
  defp frequency(%{index_frequency_minutes: minutes}) when rem(minutes, 60) == 0, do: "Every #{div(minutes, 60)} h"
  defp frequency(%{index_frequency_minutes: minutes}), do: "Every #{minutes} min"

  defp cookies(:all_operations), do: "Always"
  defp cookies(:when_needed), do: "When needed"
  defp cookies(:disabled), do: "Off"

  defp set_sources(%{assigns: assigns} = socket) do
    sources =
      SourcesQuery.visible(assigns.search)
      |> preload([s, mp], media_profile: mp)
      |> select([s], map(s, ^Source.__schema__(:fields)))
      |> order_by(^[{assigns.sort_direction, sort_attr(assigns.sort_key)}, asc: :id])
      |> limit(^assigns.limit)
      |> offset(^assigns.offset)
      |> Repo.all()

    totals = download_totals(sources)
    largest = Enum.reduce(totals, 0, fn {_, stats}, acc -> max(stats.bytes || 0, acc) end)
    rows = Enum.map(sources, &Map.put(&1, :downloads, Map.get(totals, &1.id, %{count: 0, unknown: 0, bytes: 0})))
    assign(socket, sources: rows, largest: largest)
  end

  defp download_totals([]), do: %{}

  defp download_totals(sources) do
    ids = Enum.map(sources, & &1.id)

    from(m in MediaItem,
      where: m.source_id in ^ids,
      where: ^MediaQuery.downloaded(),
      group_by: m.source_id,
      select:
        {m.source_id,
         %{count: count(m.id), bytes: sum(m.media_size_bytes), unknown: count(m.id) - count(m.media_size_bytes)}}
    )
    |> Repo.all()
    |> Map.new()
  end
end
