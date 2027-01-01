defmodule PinchflatWeb.Pages.PageController do
  use PinchflatWeb, :controller
  use Pinchflat.Media.MediaQuery

  alias Pinchflat.Repo
  alias Pinchflat.Downloading.RetryBlockedWorker
  alias Pinchflat.Sources.Source
  alias Pinchflat.Profiles.MediaProfile

  def home(conn, params) do
    done_onboarding = params["onboarding"] == "0"
    force_onboarding = params["onboarding"] == "1"

    if done_onboarding, do: Settings.set(onboarding: false)

    if force_onboarding || Settings.get!(:onboarding) do
      render_onboarding_page(conn)
    else
      render_home_page(conn)
    end
  end

  @page_size 20
  def storage(conn, params) do
    group = if params["group"] == "profiles", do: "profiles", else: "sources"
    rows = storage_rows(group)
    total = Enum.sum_by(rows, &(&1.bytes || 0))
    pages = max(ceil(length(rows) / @page_size), 1)
    page = storage_page(params["page"], pages)
    leaders = rows |> Enum.take(5) |> Enum.filter(&((&1.bytes || 0) > 0))

    render(conn, :storage,
      group: group,
      rows: Enum.slice(rows, (page - 1) * @page_size, @page_size),
      page: page,
      pages: pages,
      total: total,
      videos: Enum.sum_by(rows, & &1.videos),
      unknown: Enum.sum_by(rows, & &1.unknown),
      leaders: leaders,
      other: total - Enum.sum_by(leaders, & &1.bytes)
    )
  end

  defp storage_page(value, pages) when is_binary(value) and byte_size(value) <= 9 do
    case Integer.parse(value) do
      {page, ""} -> page |> max(1) |> min(pages)
      _ -> 1
    end
  end

  defp storage_page(_, _), do: 1

  defp storage_rows(group) do
    totals =
      from m in MediaQuery.new(),
        where: ^MediaQuery.downloaded(),
        group_by: m.source_id,
        select: %{
          source_id: m.source_id,
          videos: count(m.id),
          bytes: sum(m.media_size_bytes),
          unknown: count(m.id) - count(m.media_size_bytes)
        }

    query =
      from t in subquery(totals), join: s in Source, on: s.id == t.source_id, join: p in assoc(s, :media_profile)

    query |> storage_group(group) |> Repo.all()
  end

  defp storage_group(query, "profiles") do
    from [t, s, p] in query,
      group_by: [p.id, p.name],
      order_by: [desc: sum(t.bytes), asc: p.id],
      select: %{
        id: p.id,
        name: p.name,
        sources: count(s.id),
        videos: sum(t.videos),
        bytes: sum(t.bytes),
        unknown: sum(t.unknown)
      }
  end

  defp storage_group(query, "sources") do
    from [t, s, p] in query,
      order_by: [desc: t.bytes, asc: s.id],
      select: %{
        id: s.id,
        name: s.custom_name,
        profile: p.name,
        profile_id: p.id,
        videos: t.videos,
        bytes: t.bytes,
        unknown: t.unknown
      }
  end

  defp render_home_page(conn) do
    downloaded_media_items = where(MediaQuery.new(), ^MediaQuery.downloaded())

    conn
    |> render(:home,
      blocked_count: Repo.aggregate(RetryBlockedWorker.blocked("all"), :count, :id),
      source_count: Repo.aggregate(Source, :count, :id),
      media_item_size: Repo.aggregate(downloaded_media_items, :sum, :media_size_bytes) || 0,
      media_item_count: Repo.aggregate(downloaded_media_items, :count, :id)
    )
  end

  defp render_onboarding_page(conn) do
    Settings.set(onboarding: true)

    conn
    |> render(:onboarding_checklist,
      media_profiles_exist: Repo.exists?(MediaProfile),
      sources_exist: Repo.exists?(Source),
      layout: {Layouts, :onboarding}
    )
  end
end
