defmodule Eirinchan.BulkModerationTest do
  use Eirinchan.DataCase, async: false
  alias Eirinchan.Posts
  import Ecto.Query

  test "bulk result refers to actual deleted rows" do
    b = board_fixture(%{config_overrides: %{generation_strategy: "build_on_load"}})
    p = thread_fixture(b)
    other = thread_fixture(b, %{body: "different", subject: "two"})
    target = "192.0.2.1"

    Repo.update_all(from(row in Posts.Post, where: row.id == ^p.id),
      set: [ip_subnet: target, public_id: 1_000_000_001]
    )

    Repo.update_all(from(row in Posts.Post, where: row.id == ^other.id), set: [public_id: p.id])

    {:ok, out} =
      Posts.moderate_delete_posts_by_ip(b, target,
        config: Eirinchan.Runtime.Config.compose(nil, %{}, b.config_overrides)
      )

    assert out.deleted_post_ids == [p.id]
    assert out.count == 1
    assert out.skipped_count == 0
    refute Repo.get(Posts.Post, p.id)
    assert Repo.get(Posts.Post, other.id)
  end
end
