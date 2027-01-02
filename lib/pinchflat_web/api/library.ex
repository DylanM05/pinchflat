defmodule PinchflatWeb.Api.Library do
  @moduledoc "Read-only projections for sources, profiles and download jobs."
  import Ecto.Query

  alias Pinchflat.Downloading.DownloadQueue
  alias Pinchflat.Media.MediaItem
  alias Pinchflat.Profiles.MediaProfile
  alias Pinchflat.Repo
  alias Pinchflat.Sources.SourcesQuery

  def get("queue", query, %{read_queue: true}) do
    with {:ok, result} <- page("queue", query) do
      queue = Oban.check_queue(queue: :media_fetching)
      {:ok, Map.put(result, :paused, queue[:paused])}
    end
  end

  def get("queue", _, _), do: :forbidden

  def get(path, query, %{read_library: allowed}) when path in ["sources", "profiles"] do
    if allowed, do: page(path, query), else: :forbidden
  end

  def get("sources/" <> id, query, %{read_library: allowed}) do
    cond do
      String.contains?(id, "/") -> :missing
      not allowed -> :forbidden
      query != "" -> :invalid
      true -> with {:ok, value} <- positive(id), do: detail(value)
    end
  end

  def get(_, _, _), do: :missing

  defp positive(<<first, _::binary>> = raw) when first in ?1..?9 and byte_size(raw) <= 19 do
    case Integer.parse(raw) do
      {n, ""} when n <= 9_223_372_036_854_775_807 -> {:ok, n}
      _ -> :invalid
    end
  end

  defp positive(_), do: :invalid

  defp parse_option(param, opts) do
    with [key, raw] when key in ["cursor", "limit"] <- String.split(param, "=", parts: 2),
         false <- Map.has_key?(opts, key),
         {:ok, value} <- positive(raw) do
      {:cont, Map.put(opts, key, value)}
    else
      _ -> {:halt, :invalid}
    end
  end

  defp page(path, query) when byte_size(query) <= 64 do
    params = if query == "", do: [], else: String.split(query, "&")

    with %{} = opts <- Enum.reduce_while(params, %{}, &parse_option/2),
         size when size <= 100 <- Map.get(opts, "limit", 50) do
      cursor = Map.get(opts, "cursor", 0)
      rows = Repo.all(from row in projection(path), where: row.id > ^cursor, order_by: row.id, limit: ^(size + 1))
      {items, extra} = Enum.split(rows, size)
      {:ok, %{items: items, next_cursor: if(extra != [], do: List.last(items).id)}}
    else
      _ -> :invalid
    end
  end

  defp page(_, _), do: :invalid

  defp projection("queue"), do: DownloadQueue.api_query()

  defp projection("profiles") do
    from p in MediaProfile, where: is_nil(p.marked_for_deletion_at), select: %{id: p.id, name: p.name}
  end

  defp projection("sources") do
    from s in SourcesQuery.visible(""),
      select: %{
        id: s.id,
        name: s.custom_name,
        type: s.collection_type,
        profile_id: s.media_profile_id,
        download_media: s.download_media
      }
  end

  defp detail(id) do
    query =
      from s in projection("sources"),
        where: s.id == ^id,
        left_join: m in MediaItem,
        on: m.source_id == s.id,
        group_by: s.id,
        select_merge: %{
          index_frequency_minutes: s.index_frequency_minutes,
          last_indexed_at: s.last_indexed_at,
          min_duration_seconds: s.min_duration_seconds,
          max_duration_seconds: s.max_duration_seconds,
          stats: %{indexed: count(m.id), downloaded: count(m.media_filepath)}
        }

    case Repo.one(query) do
      nil -> :missing
      source -> {:ok, source}
    end
  end
end
