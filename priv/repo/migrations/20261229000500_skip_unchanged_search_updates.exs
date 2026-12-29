defmodule Pinchflat.Repo.Migrations.SkipUnchangedSearchUpdates do
  use Ecto.Migration

  def up do
    replace_trigger("WHEN old.title IS NOT new.title OR old.description IS NOT new.description")
  end

  def down, do: replace_trigger("")

  defp replace_trigger(condition) do
    execute "DROP TRIGGER media_items_search_index_update"

    execute """
    CREATE TRIGGER media_items_search_index_update AFTER UPDATE ON media_items
    #{condition}
    BEGIN
      UPDATE media_items_search_index
      SET title = new.title, description = new.description
      WHERE rowid = old.id;
    END;
    """
  end
end
