defmodule Eirinchan.Repo.Migrations.AddModeratorSessionVersion do
  use Ecto.Migration

  def change do
    alter table(:mod_users) do
      add :session_version, :bigint, null: false, default: 0
    end
  end
end
