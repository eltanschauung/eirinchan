defmodule Eirinchan.Posts.Persistence do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Eirinchan.AprilFoolsTeams
  alias Eirinchan.Antispam
  alias Eirinchan.Boards.BoardRecord
  alias Eirinchan.PosterIds
  alias Eirinchan.Posts.{Reply, RequestGuards, Validation}
  alias Eirinchan.Posts.Cite
  alias Eirinchan.Posts.NntpReference
  alias Eirinchan.Posts.Post
  alias Eirinchan.Posts.PostFile
  alias Eirinchan.Posts.PostFingerprint
  alias Eirinchan.Posts.ThreadFingerprint
  alias Eirinchan.Posts
  alias Eirinchan.Uploads

  # Preserve the existing persistence-only entry point for callers that manage
  # their own admission and accounting. Normal submissions enter via create/1.
  def create_post_record(board, thread, attrs, request, repo, config, now, after_insert) do
    create_post_record(board, thread, attrs, request, repo, config, now, true, after_insert)
  end

  @spec create_post_record(
          BoardRecord.t(),
          Post.t() | nil,
          map(),
          map(),
          module(),
          map(),
          DateTime.t(),
          boolean(),
          (-> :ok)
        ) ::
          {:ok, Post.t()} | {:error, term()}
  def create_post_record(
        %BoardRecord{} = board,
        thread,
        attrs,
        request,
        repo,
        config,
        now,
        upload_attempt?,
        after_insert
      ) do
    persist(
      %{
        board: board,
        thread: thread,
        attrs: attrs,
        request: request,
        repo: repo,
        config: config,
        now: now,
        upload?: upload_attempt?
      },
      after_insert
    )
  end

  def create(submission), do: persist(submission, :submission)

  defp persist(s, after_insert) do
    attrs =
      s.attrs
      |> ThreadFingerprint.put(s.thread, s.config)
      |> PostFingerprint.put(s.request, s.config)

    cleanup_key = {__MODULE__, make_ref()}

    # File moves are outside PostgreSQL. Register each one immediately, and
    # disarm compensation only once the transaction itself has returned success.
    try do
      case s.repo.transaction(fn -> transact(%{s | attrs: attrs}, after_insert, cleanup_key) end) do
        {:ok, {:admission_rejected, reason}} ->
          {:error, reason}

        {:ok, {post, removal}} ->
          Process.delete(cleanup_key)
          Eirinchan.Posts.MediaCleanup.remove(removal, s.repo)
          {:ok, post}

        {:error, _} = error ->
          error
      end
    after
      cleanup_stored_files(Process.delete(cleanup_key) || [])
    end
  end

  defp transact(%{board: board, attrs: attrs, repo: repo, config: config} = s, after_insert, key) do
    with :ok <- reject_recent_duplicate_thread(board, s.thread, attrs, repo, config, s.now),
         :ok <- reject_recent_duplicate_post(board, attrs, repo, config, s.now),
         {:ok, locked} <- lock_board(board, repo),
         {:ok, thread} <- lock_reply(s, after_insert),
         :ok <- Validation.confirm_upload(board, thread, attrs, config, repo) do
      case text_post_admission(locked, attrs, s.request, repo, config, s.upload?) do
        :ok -> write(%{s | board: locked, thread: thread}, after_insert, key)
        # Preserve browser abuse signals on refusal before any post mutation.
        {:error, reason} -> {:admission_rejected, reason}
      end
    else
      {:error, reason} -> repo.rollback(reason)
    end
  end

  # A thread can fill, move, or be locked while an upload is processed.
  # Recheck the current row only after the board allocation lock is held.
  defp lock_reply(%{thread: nil}, _), do: {:ok, nil}
  defp lock_reply(s, callback) when is_function(callback, 0), do: {:ok, s.thread}

  defp lock_reply(s, :submission) do
    query =
      from p in Post,
        where: p.board_id == ^s.board.id and p.id == ^s.thread.id and is_nil(p.thread_id),
        lock: "FOR NO KEY UPDATE"

    with %Post{} = thread <- s.repo.one(query),
         :ok <- RequestGuards.validate_thread_lock(thread, s.request, s.board),
         :ok <- Validation.validate_reply_limit(s.board, thread, s.config, s.repo),
         :ok <- Validation.validate_image_limit(s.board, thread, s.attrs, s.config, s.repo) do
      {:ok, thread}
    else
      nil -> {:error, :thread_not_found}
      {:error, _} = error -> error
    end
  end

  defp write(
         %{board: board, attrs: attrs, repo: repo, config: config, request: request} = s,
         after_insert,
         key
       ) do
    grant = Eirinchan.AccessList.lock_post_grant(request, repo)

    with :ok <-
           RequestGuards.validate_ipaccess_time(attrs, request, config, grant: grant, repo: repo),
         :ok <- Eirinchan.Polls.reserve_creation(attrs, request, config, repo),
         {:ok, attrs} <- allocate_public_id(board, attrs, repo),
         {:ok, post} <- insert_post(board, s.thread, attrs, repo, config, s.now),
         {:ok, post} <- maybe_assign_poster_id(post, attrs, repo, config),
         {:ok, post} <-
           store_uploads(board, post, Map.get(attrs, "__upload_entries__", []), repo, config, key),
         :ok <- maybe_increment_april_fools_team(post, config, repo),
         :ok <- store_citations(board, post, repo),
         :ok <- Eirinchan.AccessList.record_successful_post(grant, post, request, config, repo),
         {:ok, removal} <- finish_insert(s, post, after_insert) do
      unless s.upload?, do: Antispam.log_post(board, attrs, request, repo: repo)
      {post, removal}
    else
      {:error, reason} -> repo.rollback(reason)
    end
  end

  defp finish_insert(s, post, :submission) do
    removal = Reply.apply_effects(s.thread, s.attrs, s.config, s.repo, s.now)
    with :ok <- Posts.refresh_thread_metrics(s.thread || post, s.repo),
         :ok <- Eirinchan.Build.stage_post(s.board, post, s.config, s.repo) do
      {:ok, removal}
    end
  end

  defp finish_insert(s, post, callback) do
    with :ok <- callback.(),
         :ok <- Posts.sync_thread_metrics(s.board, post.thread_id || post.id, repo: s.repo) do
      {:ok, []}
    end
  end

  defp text_post_admission(_board, _attrs, _request, _repo, _config, true), do: :ok

  defp text_post_admission(board, attrs, request, repo, config, false) do
    # Duplicate and board locks are already held; upload admission only holds
    # this lock through its short check/insert transaction, never media work.
    Antispam.lock_post_scope(repo)
    Antispam.check_post(board, attrs, request, config, repo: repo)
  end

  defp insert_post(board, thread, attrs, repo, config, now) do
    attrs =
      attrs
      |> Map.put("board_id", board.id)
      |> Map.put("thread_id", thread && thread.id)
      |> Map.update("body", "", &(&1 || ""))
      |> Map.put("ip_subnet", request_ip_string(attrs, config))

    attrs =
      if thread,
        do: attrs,
        else:
          Map.merge(attrs, %{
            "bump_at" => now,
            "sticky" => false,
            "locked" => false,
            "cycle" => false,
            "sage" => false,
            "slug" => maybe_slugify(attrs, config)
          })

    %Post{} |> Post.create_changeset(attrs) |> repo.insert()
  end

  defp store_uploads(board, post, entries, repo, config, key) do
    entries
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, post}, fn {entry, index}, {:ok, current} ->
      suffix = if index == 0, do: nil, else: Integer.to_string(index)

      with {:ok, metadata} <- Uploads.finalize(board, current, config, entry.metadata, suffix) do
        register_stored_file(key, metadata)

        case attach_file(current, metadata, index, repo) do
          {:ok, updated} -> {:cont, {:ok, updated}}
          {:error, _} = error -> {:halt, error}
        end
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, updated} -> {:ok, repo.preload(updated, :extra_files)}
      {:error, _} = error -> error
    end
  end

  defp attach_file(post, metadata, 0, repo),
    do: post |> Post.create_changeset(metadata) |> repo.update()

  defp attach_file(post, metadata, position, repo) do
    attrs = Map.merge(metadata, %{post_id: post.id, position: position})

    with {:ok, _} <- %PostFile{} |> PostFile.create_changeset(attrs) |> repo.insert(),
         do: {:ok, post}
  end

  def store_citations(board, post, repo) do
    target_post_ids =
      post.body
      |> extract_cited_public_ids()
      |> existing_cited_post_ids(board.id, repo)

    Enum.reduce_while(target_post_ids, :ok, fn target_post_id, :ok ->
      with {:ok, _cite} <-
             %Cite{}
             |> Cite.changeset(%{post_id: post.id, target_post_id: target_post_id})
             |> repo.insert(on_conflict: :nothing, conflict_target: [:post_id, :target_post_id]),
           {:ok, _reference} <-
             %NntpReference{}
             |> NntpReference.changeset(%{post_id: post.id, target_post_id: target_post_id})
             |> repo.insert(on_conflict: :nothing, conflict_target: [:post_id, :target_post_id]) do
        {:cont, :ok}
      else
        {:error, _changeset} -> {:halt, {:error, :cite_insert_failed}}
      end
    end)
  end

  defp extract_cited_public_ids(nil), do: []

  defp extract_cited_public_ids(body) do
    Regex.scan(~r/>>(\d+)/u, body)
    |> Enum.map(fn [_, id] -> String.to_integer(id) end)
    |> Enum.uniq()
  end

  defp existing_cited_post_ids([], _board_id, _repo), do: []

  defp existing_cited_post_ids(target_public_ids, board_id, repo) do
    repo.all(
      from post in Post,
        where: post.board_id == ^board_id and post.public_id in ^target_public_ids,
        select: post.id
    )
  end

  defp lock_board(%BoardRecord{} = board, repo) do
    case repo.one(
           from board_record in BoardRecord,
             where: board_record.id == ^board.id,
             # Allocation changes only non-key board counters. This lock still
             # serializes allocations but permits flood-entry FK KEY SHARE.
             lock: "FOR NO KEY UPDATE"
         ) do
      %BoardRecord{} = locked_board -> {:ok, locked_board}
      _ -> {:error, :board_not_found}
    end
  end

  defp reject_recent_duplicate_thread(_board, thread, _attrs, _repo, _config, _now)
       when not is_nil(thread),
       do: :ok

  defp reject_recent_duplicate_thread(board, nil, attrs, repo, config, now) do
    hours = ThreadFingerprint.window_hours(config)
    fingerprint = Map.get(attrs, "thread_fingerprint")

    if hours > 0 and is_binary(fingerprint) do
      lock_scope = "duplicate-thread:#{board.id}:#{fingerprint}"
      repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [lock_scope])
      cutoff = DateTime.add(now, -hours * 60 * 60, :second)

      duplicate? =
        repo.exists?(
          from post in Post,
            where:
              post.board_id == ^board.id and is_nil(post.thread_id) and
                post.thread_fingerprint == ^fingerprint and post.inserted_at >= ^cutoff
        )

      if duplicate?, do: {:error, :duplicate_thread}, else: :ok
    else
      :ok
    end
  end

  defp reject_recent_duplicate_post(board, attrs, repo, config, now) do
    minutes = PostFingerprint.window_minutes(config)
    fingerprint = Map.get(attrs, "duplicate_post_fingerprint")
    identity = Map.get(attrs, "duplicate_post_identity")

    if minutes > 0 and is_binary(fingerprint) and is_binary(identity) do
      lock_scope = "duplicate-post:#{board.id}:#{identity}:#{fingerprint}"
      repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [lock_scope])
      cutoff = DateTime.add(now, -minutes * 60, :second)

      duplicate? =
        repo.exists?(
          from post in Post,
            where:
              post.board_id == ^board.id and post.duplicate_post_identity == ^identity and
                post.duplicate_post_fingerprint == ^fingerprint and post.inserted_at >= ^cutoff
        )

      if duplicate?, do: {:error, :duplicate_post}, else: :ok
    else
      :ok
    end
  end

  defp allocate_public_id(%BoardRecord{} = board, attrs, repo) do
    explicit_public_id =
      case Map.get(attrs, "public_id") || Map.get(attrs, :public_id) do
        value when is_integer(value) and value > 0 ->
          value

        value when is_binary(value) ->
          case Integer.parse(value) do
            {parsed, ""} when parsed > 0 -> parsed
            _ -> nil
          end

        _ ->
          nil
      end

    public_id = explicit_public_id || board.next_public_post_id || 1
    next_public_post_id = max(board.next_public_post_id || 1, public_id + 1)

    case board
         |> Ecto.Changeset.change(next_public_post_id: next_public_post_id)
         |> repo.update() do
      {:ok, _updated_board} ->
        {:ok, put_public_id_param(attrs, public_id)}

      {:error, _changeset} ->
        {:error, :board_counter_update_failed}
    end
  end

  defp put_public_id_param(attrs, value) when is_map(attrs) do
    if Enum.all?(Map.keys(attrs), &is_atom/1) do
      Map.put(attrs, :public_id, value)
    else
      Map.put(attrs, "public_id", value)
    end
  end

  defp cleanup_stored_files(metadata_list) do
    Enum.each(metadata_list, fn metadata ->
      Uploads.remove(metadata.file_path)
      Uploads.remove(metadata.thumb_path)
    end)
  end

  defp register_stored_file(cleanup_key, metadata) do
    Process.put(cleanup_key, [metadata | Process.get(cleanup_key, [])])
  end

  defp request_ip_string(attrs, %{ip_nulling: true} = config) do
    case Map.get(config, :ip_nulling_flags, 0) do
      threshold when is_integer(threshold) and threshold > 0 ->
        if submitted_flag_length(attrs) >= threshold, do: nil, else: Map.get(attrs, "ip_subnet")

      _ ->
        nil
    end
  end

  defp request_ip_string(attrs, _config), do: Map.get(attrs, "ip_subnet")

  defp maybe_assign_poster_id(%Post{} = post, attrs, repo, config) do
    identity = Map.get(attrs, "ip_subnet")
    thread_key = post.thread_id || post.id

    cond do
      not PosterIds.enabled?(config) ->
        {:ok, post}

      is_binary(post.poster_id) and post.poster_id != "" ->
        {:ok, post}

      true ->
        case PosterIds.build_label(identity, thread_key, config) do
          label when is_binary(label) ->
            case post |> Ecto.Changeset.change(poster_id: label) |> repo.update() do
              {:ok, updated_post} -> {:ok, updated_post}
              {:error, reason} -> {:error, reason}
            end

          _ ->
            {:ok, post}
        end
    end
  end

  defp maybe_increment_april_fools_team(%Post{} = post, config, repo) do
    team = post.team

    if AprilFoolsTeams.enabled?(config) and is_integer(team) do
      AprilFoolsTeams.increment_post_count(team, AprilFoolsTeams.image_post?(post), repo)
    else
      :ok
    end
  end

  defp submitted_flag_length(attrs) do
    attrs
    |> submitted_flag_value()
    |> case do
      value when is_binary(value) -> value |> String.trim() |> String.length()
      _ -> 0
    end
  end

  defp submitted_flag_value(attrs) do
    Map.get(attrs, "user_flag") || Map.get(attrs, "flags")
  end

  defp maybe_slugify(attrs, config) do
    if config.slugify do
      attrs
      |> Map.get("subject")
      |> case do
        nil ->
          nil

        subject ->
          slug =
            subject
            |> String.downcase()
            |> String.replace(~r/[^a-z0-9]+/u, "-")
            |> String.trim("-")
            |> String.slice(0, config.slug_max_size)

          if slug == "", do: nil, else: slug
      end
    else
      nil
    end
  end
end
