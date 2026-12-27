defmodule Eirinchan.Repo.Migrations.CreateAccessSessions do
  use Ecto.Migration

  def change do
    create table(:access_sessions, primary_key: false) do
      add :digest, :binary, primary_key: true
      add :ip, :string, null: false
      add :country_code, :string, size: 2
      add :password, :text, null: false
      add :authenticated_at, :utc_datetime_usec, null: false
      add :expires_at, :utc_datetime_usec, null: false
      add :post_count, :bigint, null: false, default: 0
    end

    create index(:access_sessions, [:expires_at])
    create index(:access_sessions, [:authenticated_at])

    alter table(:ip_access_entries) do
      add :country_code, :string, size: 2
    end

    # A legacy grant covers a range. Only attribute a country when its linked
    # post snapshots agree. Never promote a posting IP to the original login IP.
    execute """
            UPDATE ip_access_entries e SET country_code = c.country
            FROM (
              SELECT authenticated_at, min(country_code) AS country
              FROM post_auth_contexts
              WHERE authenticated_at IS NOT NULL AND country_code IS NOT NULL
              GROUP BY authenticated_at
              HAVING count(DISTINCT country_code) = 1
            ) c
            WHERE e.authenticated_at = c.authenticated_at
            """,
            "SELECT 1"
  end
end
