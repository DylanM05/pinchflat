defmodule Pinchflat.Repo.Migrations.AddQueueReads do
  use Ecto.Migration

  def change do
    alter table(:api_access) do
      add :read_queue, :boolean, null: false, default: false
    end
  end
end
