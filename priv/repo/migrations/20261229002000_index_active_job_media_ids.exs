defmodule Pinchflat.Repo.Migrations.IndexActiveJobMediaIds do
  use Ecto.Migration

  def change do
    create index(:oban_jobs, ["json_extract(args, '$.id')"],
             name: :oban_jobs_active_media_id_index,
             where: "state IN ('available','scheduled','retryable','executing')"
           )
  end
end
