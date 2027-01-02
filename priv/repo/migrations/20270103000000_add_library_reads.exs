defmodule Pinchflat.Repo.Migrations.AddLibraryReads do
  use Ecto.Migration

  def change do
    alter table(:api_access) do
      add :read_library, :boolean, null: false, default: false
    end
  end
end
