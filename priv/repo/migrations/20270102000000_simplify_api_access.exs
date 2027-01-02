defmodule Pinchflat.Repo.Migrations.SimplifyApiAccess do
  use Ecto.Migration

  def up do
    drop_if_exists table(:api_keys)

    alter table(:api_access) do
      add :key_digest, :binary
      add :generation, :integer, null: false, default: 0
    end

    execute "UPDATE api_access SET mode = 'off'"
  end

  def down do
    execute "UPDATE api_access SET mode = 'off'"

    alter table(:api_access) do
      remove :key_digest
      remove :generation
    end

    create table(:api_keys, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :name, :string, null: false
      add :digest, :binary, null: false
      add :generation, :integer, null: false, default: 1
    end

    create unique_index(:api_keys, [:digest])
    create unique_index(:api_keys, [:name])
  end
end
