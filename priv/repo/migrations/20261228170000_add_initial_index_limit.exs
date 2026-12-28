defmodule Pinchflat.Repo.Migrations.AddInitialIndexLimit do
  use Ecto.Migration

  def change do
    alter table(:sources) do
      add :initial_index_limit, :integer
    end
  end
end
