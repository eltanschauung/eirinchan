defmodule Eirinchan.Repo.Migrations.AddBanAuthEvidence do
  use Ecto.Migration

  def change do
    alter table(:bans) do
      add :auth_password, :text
    end
  end
end
