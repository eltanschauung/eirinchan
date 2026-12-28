defmodule Eirinchan.BulkModerationTest do
  use Eirinchan.DataCase, async: false
  alias Eirinchan.Posts
  import Ecto.Query

  defmodule FailedDeleteRepo do
    defdelegate all(query), to: Eirinchan.Repo
    defdelegate get_by(schema, clauses), to: Eirinchan.Repo
    defdelegate preload(post, keys), to: Eirinchan.Repo
    def transaction(_), do: {:error, :failed}
  end

  test "a failed deletion is reported separately and leaves the selected row intact" do
    b = board_fixture()
    post = thread_fixture(b)
    target = "192.0.2.1"
    Repo.update_all(from(row in Posts.Post, where: row.id == ^post.id), set: [ip_subnet: target])

    assert {:ok, %{count: 0, failed_count: 1, skipped_count: 0, deleted_post_ids: []}} =
             Posts.moderate_delete_posts_by_ip(b, target, repo: FailedDeleteRepo)
    assert Repo.get(Posts.Post, post.id)
  end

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
