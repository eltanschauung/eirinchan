defmodule Eirinchan.ThreadWatcher.Snapshot do
  @moduledoc false

  import Ecto.Query, warn: false

  alias Eirinchan.BrowserIdentity
  alias Eirinchan.Posts.Post
  alias Eirinchan.Repo
  alias Eirinchan.ThreadWatcher.{Queries, SeenMention}

  @empty_metrics %{watcher_count: 0, watcher_unread_count: 0, watcher_you_count: 0}
  @empty_snapshot %{
    metrics: @empty_metrics,
    watch_state_by_board: %{},
    summaries: []
  }

  def empty, do: @empty_snapshot

  def build(browser_identity, opts \\ []) when is_binary(browser_identity) do
    repo = Keyword.get(opts, :repo, Repo)
    browser_ref = BrowserIdentity.reference(browser_identity)
    summaries? = Keyword.get(opts, :summaries, false)
    rows = browser_ref |> rows(summaries?) |> repo.all()

    %{
      metrics: metrics(rows),
      watch_state_by_board: watch_state_by_board(rows),
      summaries: if(summaries?, do: summaries(rows), else: [])
    }
  end

  def totals(ref) do
    from([counts: c] in activity(ref),
      select: %{
        watcher_count: count(),
        watcher_unread_count: fragment("COALESCE(SUM(?), 0)::bigint", c.unread),
        watcher_you_count: fragment("COALESCE(SUM(?), 0)::bigint", c.mentions)
      }
    )
    |> Repo.one()
  end

  # Aggregate within each watch so the outer query never groups post bodies.
  # Acknowledgement hides only the mention, never the ordinary unread reply.
  defp activity(ref) do
    counts =
      from p in Post,
        as: :reply,
        left_join: seen in SeenMention,
        on: seen.watch_id == parent_as(:watch).id and seen.post_id == p.id,
        left_lateral_join: m in subquery(Queries.mention(ref)),
        on: is_nil(seen.post_id),
        where:
          p.board_id == parent_as(:thread).board_id and p.thread_id == parent_as(:thread).id and
            p.id > coalesce(parent_as(:watch).last_seen_post_id, parent_as(:thread).id),
        select: %{
          unread: count(p.id),
          mentions: count(m.post_id),
          latest: filter(max(p.public_id), not is_nil(m.post_id))
        }

    from [watch: w] in Queries.tracked(ref),
      inner_lateral_join: c in subquery(counts),
      as: :counts,
      on: true,
      where: w.activated
  end

  defp rows(ref, summaries?) do
    query =
      from [watch: w, thread: t, board: b, counts: c] in activity(ref),
        left_join: last in Post,
        on:
          last.id == w.last_seen_post_id and last.board_id == t.board_id and
            (last.id == t.id or last.thread_id == t.id),
        select: %{
          board_uri: b.uri,
          thread_id: t.public_id,
          last_seen_post_id: coalesce(last.public_id, t.public_id),
          unread_count: c.unread,
          you_unread_count: c.mentions
        }

    if summaries?, do: with_details(query), else: query
  end

  # Ordinary board pages never select post bodies or scan already read replies.
  defp with_details(query) do
    latest =
      from p in Post,
        where: p.board_id == parent_as(:thread).board_id and p.thread_id == parent_as(:thread).id,
        select: max(p.public_id)

    from [watch: w, thread: t, board: b, counts: c] in query,
      select_merge: %{
        board_title: b.title,
        subject: t.subject,
        body: t.body,
        slug: t.slug,
        inserted_at: t.inserted_at,
        updated_at: w.updated_at,
        post_count: coalesce(t.cached_reply_count, 0) + 1,
        last_post_id: fragment("GREATEST(?, ?)", t.public_id, subquery(latest)),
        you_unread_post_id: c.latest
      }
  end

  defp metrics(rows) do
    Enum.reduce(rows, @empty_metrics, fn row, acc ->
      %{
        watcher_count: acc.watcher_count + 1,
        watcher_unread_count: acc.watcher_unread_count + row.unread_count,
        watcher_you_count: acc.watcher_you_count + row.you_unread_count
      }
    end)
  end

  defp watch_state_by_board(rows) do
    Enum.reduce(rows, %{}, fn row, acc ->
      state =
        row
        |> Map.take([:unread_count, :you_unread_count, :last_seen_post_id])
        |> Map.put(:watched, true)

      Map.update(
        acc,
        row.board_uri,
        %{row.thread_id => state},
        &Map.put(&1, row.thread_id, state)
      )
    end)
  end

  defp summaries(rows) do
    rows
    |> Enum.map(fn row ->
      {body, summary} = Map.pop!(row, :body)
      Map.put(summary, :excerpt, excerpt(body))
    end)
    |> Enum.sort_by(
      fn s ->
        {s.you_unread_count > 0, s.unread_count > 0, DateTime.to_unix(s.updated_at),
         s.last_post_id}
      end,
      :desc
    )
  end

  defp excerpt(body) when is_binary(body) do
    body
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
    |> case do
      "" -> nil
      value -> if String.length(value) > 80, do: String.slice(value, 0, 77) <> "...", else: value
    end
  end

  defp excerpt(_), do: nil
end
