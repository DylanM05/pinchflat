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
        get_pagination_attributes(sources_query(), 1, limit)
      )

    socket
    |> assign(initial_params)
    |> assign(selection: nil, changes: %{}, message: nil)
    |> set_sources()
    |> then(&{:ok, &1})
  end

  def handle_event("page_change", %{"direction" => direction}, %{assigns: assigns} = socket) do
    new_page = update_page_number(assigns.page, direction, assigns.total_pages)

    socket
    |> assign(get_pagination_attributes(sources_query(), new_page, assigns.limit))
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

  def handle_event("bulk_edit", _, socket) do
    selection = if socket.assigns.selection, do: nil, else: %{}
    {:noreply, socket |> assign(selection: selection, changes: %{}, message: nil) |> set_sources()}
  end

  def handle_event("select_all", _, socket) do
    {:noreply, assign(socket, selection: BulkEdit.select_all(), message: nil)}
  end

  def handle_event("select_source", %{"id" => id}, socket) do
    selected = socket.assigns.selection || %{}

    selection =
      case Enum.find(socket.assigns.sources, &(to_string(&1.id) == id)) do
        nil -> selected
        source when is_map_key(selected, source.id) -> Map.delete(selected, source.id)
        source -> Map.put(selected, source.id, source)
      end

    changes = if selection == %{}, do: %{}, else: socket.assigns.changes
    {:noreply, assign(socket, selection: selection, changes: changes, message: nil)}
  end

  def handle_event("bulk_change", %{"settings" => changes}, socket) do
    {:noreply, assign(socket, changes: changes, message: nil)}
  end

  def handle_event("bulk_save", %{"settings" => params}, socket) do
    ids = Map.keys(socket.assigns.selection || %{})

    case BulkEdit.update(ids, params) do
      {:ok, :ok} ->
        socket = assign(socket, selection: nil, changes: %{}, message: "Source settings saved.")
        {:noreply, set_sources(socket)}

      {:error, :stale} ->
        socket = assign(socket, selection: %{}, changes: %{}, message: "Source list changed. Select sources again.")
        {:noreply, set_sources(socket)}

      {:error, :invalid} ->
        {:noreply, assign(socket, message: "Choose at least one valid setting. Nothing was changed.")}
    end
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

  defp prompt(selection, field) do
    case Enum.uniq_by(Map.values(selection), &Map.fetch!(&1, field)) do
      [_] -> "Keep unchanged"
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
      sources_query()
      |> order_by(^[{assigns.sort_direction, sort_attr(assigns.sort_key)}, asc: :id])
      |> limit(^assigns.limit)
      |> offset(^assigns.offset)
      |> Repo.all()

    assign(socket, %{sources: sources})
  end

  defp sources_query do
    downloaded_subquery =
      from(
        m in MediaItem,
        select: %{downloaded_count: count(m.id), source_id: m.source_id},
        where: ^MediaQuery.downloaded(),
        group_by: m.source_id
      )

    from s in Source,
      as: :source,
      inner_join: mp in assoc(s, :media_profile),
      left_join: d in subquery(downloaded_subquery),
      on: d.source_id == s.id,
      where: is_nil(s.marked_for_deletion_at) and is_nil(mp.marked_for_deletion_at),
      preload: [media_profile: mp],
      select: map(s, ^Source.__schema__(:fields)),
      select_merge: %{downloaded_count: coalesce(d.downloaded_count, 0)}
  end
end
