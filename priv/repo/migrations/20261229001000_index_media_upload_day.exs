defmodule Pinchflat.Repo.Migrations.IndexMediaUploadDay do
  use Ecto.Migration

  def change do
    create index(:media_items, [:source_id, "date(uploaded_at)", :upload_date_index],
             name: :media_items_source_upload_day_index
           )
  end
end
