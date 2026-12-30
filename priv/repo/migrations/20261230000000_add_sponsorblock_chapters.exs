defmodule Pinchflat.Repo.Migrations.AddSponsorblockChapters do
  use Ecto.Migration

  def change do
    alter table(:media_profiles) do
      add :sponsorblock_chapters, {:array, :string}, null: false, default: []
    end
  end
end
