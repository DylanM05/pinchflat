defmodule Pinchflat.Sources.BulkEdit do
  @moduledoc "Apply explicit settings to a selection of sources, preserving all other values."
  import Ecto.Query

  alias Pinchflat.Repo
  alias Pinchflat.Sources

  @fields ~w(cookie_behaviour enabled download_media skip_members_only)a
  @snapshot [:custom_name, :collection_name | @fields]

  def select_all(search \\ "") do
    editable(search)
    |> select([s], map(s, ^[:id | @snapshot]))
    |> Repo.all()
    |> Map.new(&{&1.id, &1})
  end

  def update(selection, params, search) do
    ids = Map.keys(selection)
    changes = params |> Map.take(Enum.map(@fields, &to_string/1)) |> Map.reject(fn {_, value} -> value == "" end)

    if ids == [] or map_size(changes) == 0 or not Enum.all?(changes, &valid?/1) do
      {:error, :invalid}
    else
      Repo.transaction(fn ->
        sources = editable(search) |> where([s], s.id in ^ids) |> Repo.all()
        if length(sources) != length(ids), do: Repo.rollback(:stale)

        Enum.each(sources, fn source ->
          if Map.take(source, @snapshot) != Map.take(selection[source.id], @snapshot), do: Repo.rollback(:stale)

          case Sources.update_download_settings(source, changes) do
            {:ok, _} -> :ok
            {:error, _} -> Repo.rollback(:invalid)
          end
        end)
      end)
    end
  end

  defp valid?({"cookie_behaviour", value}), do: value in ~w(disabled when_needed all_operations)
  defp valid?({_, value}), do: value in ~w(true false)

  defp editable(search), do: Pinchflat.Sources.SourcesQuery.visible(search)
end
