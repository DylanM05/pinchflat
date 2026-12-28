defmodule Pinchflat.Repo.Migrations.AddDownloadHold do
  use Ecto.Migration

  def change do
    alter table(:media_items) do
      add :download_hold, :string
    end

    # Classify saved failures once, without contacting YouTube or changing manual ignores.
    execute(
      """
      UPDATE media_items SET download_hold = CASE
        WHEN replace(last_error, '’', '''') LIKE '%sign in to confirm you''re not a bot%' THEN 'verification'
        WHEN replace(last_error, '’', '''') LIKE '%this video is available to this channel''s members%'
          OR last_error LIKE '%join this channel to get access to members-only content%' THEN 'membership'
        WHEN last_error LIKE '%Sign in to confirm%' THEN 'sign_in'
        WHEN last_error LIKE '%Video unavailable%' THEN 'unavailable'
      END WHERE media_filepath IS NULL AND last_error IS NOT NULL
      """,
      "SELECT 1"
    )
  end
end
