defmodule Eirinchan.Repo.Migrations.AddCookieBanTargets do
  use Ecto.Migration

  def change do
    for table_name <- [:posts, :bans, :access_sessions] do
      alter table(table_name) do
        add :cookie_ref, :string, size: 43
      end
    end

    execute """
            ALTER TABLE bans DROP CONSTRAINT bans_target,
            ADD CONSTRAINT bans_target CHECK (
              NULLIF(btrim(ip_subnet), '') IS NOT NULL OR
              NULLIF(btrim(user_agent), '') IS NOT NULL OR
              NULLIF(btrim(cookie_ref), '') IS NOT NULL)
            """,
            """
            ALTER TABLE bans DROP CONSTRAINT bans_target,
            ADD CONSTRAINT bans_target CHECK (
              NULLIF(btrim(ip_subnet), '') IS NOT NULL OR NULLIF(btrim(user_agent), '') IS NOT NULL)
            """
  end
end
