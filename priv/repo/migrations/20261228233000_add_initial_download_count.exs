defmodule Pinchflat.Repo.Migrations.AddInitialDownloadCount do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :initial_download_count, :integer
    end

    alter table(:media_items) do
      add :in_download_window, :boolean, null: false, default: false
    end
  end
end
