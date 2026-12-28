defmodule Eirinchan.Repo.Migrations.QueueRemovedMedia do
  use Ecto.Migration

  def change do
    create table(:pending_media_deletions) do
      add :path, :text, null: false
    end
  end
end
