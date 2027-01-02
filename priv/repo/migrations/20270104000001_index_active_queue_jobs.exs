defmodule Pinchflat.Repo.Migrations.IndexActiveQueueJobs do
  use Ecto.Migration

  def change do
    create index(:oban_jobs, [:queue, :worker, :id],
             name: :oban_jobs_active_queue_worker_id_index,
             where: "state IN ('available','scheduled','retryable','executing')"
           )
  end
end
