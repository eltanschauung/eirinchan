defmodule Eirinchan.Repo.Migrations.AddSeenWatcherMentions do
  use Ecto.Migration

  def change do
    create table(:seen_watcher_mentions, primary_key: false) do
      add :watch_id, references(:thread_watches, on_delete: :delete_all), primary_key: true
      add :post_id, references(:posts, on_delete: :delete_all), primary_key: true
    end

    create index(:seen_watcher_mentions, [:post_id])
  end
end
