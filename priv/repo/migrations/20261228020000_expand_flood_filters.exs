defmodule Eirinchan.Repo.Migrations.ExpandFloodFilters do
  use Ecto.Migration

  def change do
    alter table(:flood_entries) do
      add :file_hash, :string
      add :is_reply, :boolean
    end

    create table(:robot_hashes, primary_key: false) do
      add :hash, :binary, primary_key: true
    end

    create table(:robot_mutes) do
      add :ip_subnet, :string, null: false
      add :inserted_at, :utc_datetime_usec, null: false
    end

    create index(:robot_mutes, [:ip_subnet, :inserted_at])
  end
end
