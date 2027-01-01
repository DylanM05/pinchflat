defmodule Pinchflat.Repo.Migrations.CreateApiKeys do
  use Ecto.Migration

  def change do
    create table(:api_access) do
      add :mode, :string, null: false
    end

    execute "INSERT INTO api_access (id, mode) VALUES (1, 'inherit')", "DELETE FROM api_access"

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
