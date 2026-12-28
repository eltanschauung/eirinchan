defmodule Eirinchan.Repo.Migrations.AllowSharedReportDismissalTime do
  use Ecto.Migration

  def up do
    # Open reports with identical reasons are allowed (NULL dismissed_at).
    # They must also be able to share a single moderation timestamp.
    create(index(:reports, [:post_id]))

    drop(
      unique_index(:reports, [:post_id, :reason, :dismissed_at],
        name: :reports_post_reason_dismissed_unique_index
      )
    )
  end
end
