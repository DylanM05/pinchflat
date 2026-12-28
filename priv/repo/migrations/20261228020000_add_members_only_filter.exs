defmodule Pinchflat.Repo.Migrations.AddMembersOnlyFilter do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :skip_members_only, :boolean, default: false, null: false
    end

    alter table(:media_items) do
      add :availability, :string
    end

    # Recognize restrictions already reported by yt-dlp without requesting
    # each video again. Keep the original diagnostic for the item page.
    execute(
      """
      UPDATE media_items SET availability = 'subscriber_only'
      WHERE last_error IS NOT NULL AND (
        replace(last_error, '’', '''') LIKE '%This video is available to this channel''s members%'
        OR last_error LIKE '%Join this channel to get access to members-only content%'
      )
      """,
      "SELECT 1"
    )
  end
end
