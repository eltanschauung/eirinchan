defmodule Eirinchan.ThreadWatcher.Queries do
  @moduledoc false
  import Ecto.Query
  alias Eirinchan.Boards.BoardRecord
  alias Eirinchan.PostOwnership.Ownership
  alias Eirinchan.Posts.{Cite, Post}
  alias Eirinchan.ThreadWatcher.Watch

  # Resolve the current board through the OP. The stored URI can predate a move.
  def tracked(ref) do
    from w in Watch,
      as: :watch,
      join: t in Post,
      as: :thread,
      on: t.id == w.thread_id and is_nil(t.thread_id),
      join: b in BoardRecord,
      as: :board,
      on: b.id == t.board_id,
      where: w.browser_ref == ^ref
  end

  def unread(ref) do
    from [watch: w, thread: t] in tracked(ref),
      join: p in Post,
      as: :reply,
      on:
        p.board_id == t.board_id and p.thread_id == t.id and
          p.id > coalesce(w.last_seen_post_id, t.id),
      where: w.activated
  end

  # A single reply can quote several owned posts. Only its existence matters.
  def mention(ref) do
    from c in Cite,
      join: o in Ownership,
      on: o.post_id == c.target_post_id,
      where: o.browser_ref == ^ref and c.post_id == parent_as(:reply).id,
      select: %{post_id: c.post_id},
      limit: 1
  end
end
