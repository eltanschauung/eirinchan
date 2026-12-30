defmodule Eirinchan.ThreadWatcher do
  @moduledoc """
  Browser-scoped thread watches. Storage uses internal IDs so watches follow moves.
  Snapshots and HTTP clients use board-local public IDs.

  Explicit watches are active immediately. A reply starts a latent watch until
  someone else replies. Reading advances one cursor per thread, while viewing
  an individual mention on the index acknowledges only that reply.
  """
  import Ecto.Query

  alias Eirinchan.BrowserIdentity
  alias Eirinchan.Boards.BoardRecord
  alias Eirinchan.ThreadWatcher.Queries
  alias Eirinchan.Posts.Post
  alias Eirinchan.Repo
  alias Eirinchan.Runtime.Config
  alias Eirinchan.ThreadWatcher.SeenMention
  alias Eirinchan.ThreadWatcher.Snapshot
  alias Eirinchan.ThreadWatcher.Watch

  @default_max_threads 500

  def snapshot(browser_identity, opts \\ []) when is_binary(browser_identity) do
    Snapshot.build(browser_identity, opts)
  end

  def empty_snapshot, do: Snapshot.empty()

  # Watcher endpoints use board-local public IDs only. Never fall back to an
  # internal primary key that could refer to a different thread.
  def public_post(board_id, public_id) do
    Repo.one(
      from p in Post,
        where: p.board_id == ^board_id and p.public_id == ^public_id,
        select: %{id: p.id, thread_id: p.thread_id}
    )
  end

  def list_watches(browser_identity) when is_binary(browser_identity) do
    browser_ref = BrowserIdentity.reference(browser_identity)

    from([watch: watch, board: board] in Queries.tracked(browser_ref),
      order_by: [asc: board.uri, desc: watch.updated_at],
      select: {watch, board.uri}
    )
    |> Repo.all()
    |> Enum.map(fn {watch, board_uri} -> %{watch | board_uri: board_uri} end)
  end

  def list_watch_summaries(browser_identity) when is_binary(browser_identity) do
    browser_identity
    |> snapshot(summaries: true)
    |> Map.fetch!(:summaries)
  end

  def current_last_post_id(board_uri, thread_id)
      when is_binary(board_uri) and is_integer(thread_id) do
    from(post in Post,
      where:
        post.board_id in subquery(
          from(board in BoardRecord, where: board.uri == ^board_uri, select: board.id)
        ),
      where: post.id == ^thread_id or post.thread_id == ^thread_id,
      select: max(post.id)
    )
    |> Repo.one()
    |> Kernel.||(thread_id)
  end

  def watched_thread_ids(browser_identity, board_uri)
      when is_binary(browser_identity) and is_binary(board_uri) do
    browser_ref = BrowserIdentity.reference(browser_identity)

    from([watch: watch, board: board] in Queries.tracked(browser_ref),
      where: board.uri == ^board_uri,
      select: watch.thread_id
    )
    |> Repo.all()
    |> MapSet.new()
  end

  # Index and catalog fragments only render the watch toggle. Use the
  # current OP board after moves and omit dormant automatic watches.
  def visible_toggles(browser_identity, board_id, thread_ids) do
    ref = BrowserIdentity.reference(browser_identity)

    from(w in Watch,
      join: t in Post,
      on: t.id == w.thread_id,
      where: w.browser_ref == ^ref and w.activated and w.thread_id in ^thread_ids,
      where: t.board_id == ^board_id and is_nil(t.thread_id),
      select: t.public_id
    )
    |> Repo.all()
    |> Map.new(&{&1, %{watched: true}})
  end

  def watch_state_for_board(browser_identity, board_uri)
      when is_binary(browser_identity) and is_binary(board_uri) do
    browser_identity
    |> snapshot()
    |> Map.fetch!(:watch_state_by_board)
    |> Map.get(board_uri, %{})
  end

  def watch_count(browser_identity) when is_binary(browser_identity) do
    ref = BrowserIdentity.reference(browser_identity)
    Repo.one(from [watch: w] in Queries.tracked(ref), where: w.activated, select: count())
  end

  def watch_metrics(browser_identity) when is_binary(browser_identity) do
    browser_identity
    |> BrowserIdentity.reference()
    |> Snapshot.totals()
  end

  def watched?(browser_identity, board_uri, thread_id)
      when is_binary(browser_identity) and is_binary(board_uri) and is_integer(thread_id) do
    browser_ref = BrowserIdentity.reference(browser_identity)

    Repo.exists?(
      from [watch: w, board: b] in Queries.tracked(browser_ref),
        where: b.uri == ^board_uri and w.thread_id == ^thread_id
    )
  end

  def watch_thread(browser_identity, board_uri, thread_id, attrs \\ %{}, opts \\ [])
      when is_binary(browser_identity) and is_binary(board_uri) and is_integer(thread_id) do
    browser_ref = BrowserIdentity.reference(browser_identity)
    attrs = Map.new(attrs)
    max_threads = Config.positive_integer(Keyword.get(opts, :max_threads), @default_max_threads)

    last_seen_post_id =
      Map.get(attrs, :last_seen_post_id, Map.get(attrs, "last_seen_post_id"))

    watch =
      Watch.changeset(%Watch{}, %{
        browser_ref: browser_ref,
        board_uri: board_uri,
        thread_id: thread_id,
        activated: Map.get(attrs, :activated, Map.get(attrs, "activated", true)),
        last_seen_post_id: last_seen_post_id
      })

    with_browser_lock(browser_ref, fn ->
      unless watch.valid?, do: Repo.rollback(watch)
      seen = Ecto.Changeset.get_field(watch, :last_seen_post_id)
      validate_target!(board_uri, thread_id, seen)
      ensure_capacity!(browser_ref, thread_id, max_threads)

      # Re-watching and automatic watches can only advance the cursor and activation.
      merge =
        from w in Watch,
          update: [
            set: [
              board_uri: ^board_uri,
              activated: fragment("? OR EXCLUDED.activated", w.activated),
              last_seen_post_id:
                fragment("GREATEST(?, EXCLUDED.last_seen_post_id)", w.last_seen_post_id),
              updated_at: fragment("EXCLUDED.updated_at")
            ]
          ]

      case Repo.insert(watch,
             on_conflict: merge,
             conflict_target: [:browser_ref, :thread_id],
             returning: true
           ) do
        {:ok, stored} ->
          if seen, do: discard_seen_mentions(stored)
          stored

        {:error, changeset} ->
          Repo.rollback(changeset)
      end
    end)
  end

  defp validate_target!(board_uri, thread_id, seen) do
    query =
      from t in Post,
        join: b in BoardRecord,
        on: b.id == t.board_id,
        where: b.uri == ^board_uri and t.id == ^thread_id and is_nil(t.thread_id)

    query =
      if seen && seen != thread_id do
        from [t] in query,
          join: p in Post,
          on: p.board_id == t.board_id and p.thread_id == t.id and p.id == ^seen
      else
        query
      end

    unless Repo.exists?(query), do: Repo.rollback(:invalid_last_seen_post)
  end

  defp with_browser_lock(browser_ref, callback) do
    Repo.transaction(fn ->
      lock_browser_state(browser_ref)
      callback.()
    end)
  end

  defp lock_browser_state(browser_ref) do
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [browser_ref])
    :ok
  end

  defp ensure_capacity!(ref, thread_id, max_threads) do
    {total, existing} =
      Repo.one(
        from w in Watch,
          where: w.browser_ref == ^ref,
          select: {count(), filter(count(), w.thread_id == ^thread_id)}
      )

    if total >= max_threads and existing == 0, do: Repo.rollback(:watch_limit)
  end

  def activate_for_reply(thread_id, excluded_browser_identity \\ nil)
      when is_integer(thread_id) and
             (is_binary(excluded_browser_identity) or is_nil(excluded_browser_identity)) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    query =
      from(watch in Watch,
        where: watch.thread_id == ^thread_id and not watch.activated
      )

    query =
      if is_binary(excluded_browser_identity) do
        excluded_browser_ref = BrowserIdentity.reference(excluded_browser_identity)
        from(watch in query, where: watch.browser_ref != ^excluded_browser_ref)
      else
        query
      end

    {count, _} = Repo.update_all(query, set: [activated: true, updated_at: now])
    {:ok, count}
  end

  def unwatch_thread(browser_identity, board_uri, thread_id)
      when is_binary(browser_identity) and is_binary(board_uri) and is_integer(thread_id) do
    browser_ref = BrowserIdentity.reference(browser_identity)

    with_browser_lock(browser_ref, fn ->
      from([watch: w, board: b] in Queries.tracked(browser_ref),
        where: w.thread_id == ^thread_id and b.uri == ^board_uri
      )
      |> Repo.delete_all()
      |> elem(0)
    end)
  end

  def clear_watches(browser_identity) when is_binary(browser_identity) do
    browser_ref = BrowserIdentity.reference(browser_identity)

    with_browser_lock(browser_ref, fn ->
      {count, _} =
        Repo.delete_all(
          from watch in Watch,
            where: watch.browser_ref == ^browser_ref
        )

      count
    end)
  end

  def reconcile_moved_watches(browser_identity, board_uri \\ nil)
      when is_binary(browser_identity) and (is_binary(board_uri) or is_nil(board_uri)) do
    browser_ref = BrowserIdentity.reference(browser_identity)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    query =
      from([watch: watch, board: board] in Queries.tracked(browser_ref),
        where: watch.board_uri != board.uri,
        update: [set: [board_uri: board.uri, updated_at: ^now]]
      )

    query =
      if is_binary(board_uri) do
        from([watch, _thread, board] in query,
          where: watch.board_uri == ^board_uri or board.uri == ^board_uri
        )
      else
        query
      end

    {:ok, :ok} =
      with_browser_lock(browser_ref, fn ->
        _ = Repo.update_all(query, [])
        :ok
      end)

    :ok
  end

  def purge_missing_watches(browser_identity, board_uri \\ nil)
      when is_binary(browser_identity) and (is_binary(board_uri) or is_nil(board_uri)) do
    case delete_missing(browser_identity, board_uri) do
      {:ok, count} -> {count, nil}
      error -> error
    end
  end

  def unwatch_stale_threads(browser_identity, board_uri)
      when is_binary(browser_identity) and is_binary(board_uri),
      do: delete_missing(browser_identity, board_uri)

  defp delete_missing(identity, board_uri) do
    ref = BrowserIdentity.reference(identity)
    threads = from t in Post, where: is_nil(t.thread_id), select: t.id
    query = from w in Watch, where: w.browser_ref == ^ref and w.thread_id not in subquery(threads)
    query = if board_uri, do: where(query, [w], w.board_uri == ^board_uri), else: query
    with_browser_lock(ref, fn -> Repo.delete_all(query) |> elem(0) end)
  end

  def acknowledge_mentions(browser_identity, board_uri, public_ids)
      when is_binary(browser_identity) and is_binary(board_uri) and is_list(public_ids) do
    browser_ref = BrowserIdentity.reference(browser_identity)

    with_browser_lock(browser_ref, fn ->
      eligible_mentions =
        from [watch: w, board: b, reply: p] in Queries.unread(browser_ref),
          where: b.uri == ^board_uri and p.public_id in ^public_ids,
          where: exists(subquery(Queries.mention(browser_ref))),
          select: %{watch_id: w.id, post_id: p.id}

      {count, _} = Repo.insert_all(SeenMention, eligible_mentions, on_conflict: :nothing)
      count
    end)
  end

  # Polls usually have no cursor to move. Only enter the serialized write
  # path for a potential advance; mark_seen revalidates after taking the lock.
  def advance_if_watched(browser_identity, board_uri, thread_id, last_seen_post_id) do
    ref = BrowserIdentity.reference(browser_identity)

    pending =
      from w in Watch,
        where: w.browser_ref == ^ref and w.thread_id == ^thread_id,
        where: is_nil(w.last_seen_post_id) or w.last_seen_post_id < ^last_seen_post_id

    if Repo.exists?(pending) do
      mark_seen(ref, board_uri, thread_id, last_seen_post_id)
    else
      :unchanged
    end
  end

  def mark_seen(browser_identity, board_uri, thread_id, last_seen_post_id)
      when is_binary(browser_identity) and is_binary(board_uri) and is_integer(thread_id) and
             is_integer(last_seen_post_id) do
    browser_ref = BrowserIdentity.reference(browser_identity)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    with_browser_lock(browser_ref, fn ->
      do_mark_seen(browser_ref, board_uri, thread_id, last_seen_post_id, now)
    end)
  end

  defp do_mark_seen(browser_ref, board_uri, thread_id, last_seen_post_id, now) do
    valid_watch_query =
      from([watch: watch, thread: thread, board: board] in Queries.tracked(browser_ref),
        join: seen_post in Post,
        on:
          seen_post.board_id == thread.board_id and seen_post.id == ^last_seen_post_id and
            (seen_post.id == thread.id or seen_post.thread_id == thread.id),
        where: watch.thread_id == ^thread_id and board.uri == ^board_uri
      )

    advancing =
      from [w] in valid_watch_query,
        where: is_nil(w.last_seen_post_id) or w.last_seen_post_id < ^last_seen_post_id,
        select: w

    case Repo.update_all(advancing, set: [last_seen_post_id: last_seen_post_id, updated_at: now]) do
      {0, _} ->
        Repo.one(valid_watch_query)

      {1, [watch]} ->
        discard_seen_mentions(watch)
        watch
    end
  end

  defp discard_seen_mentions(watch) do
    Repo.delete_all(
      from m in SeenMention,
        where: m.watch_id == ^watch.id and m.post_id <= ^watch.last_seen_post_id
    )
  end
end
