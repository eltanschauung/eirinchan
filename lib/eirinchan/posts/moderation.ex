defmodule Eirinchan.Posts.Moderation do
  @moduledoc false

  require Logger

  import Ecto.Query, only: [from: 2]

  alias Eirinchan.Build
  alias Eirinchan.Bans
  alias Eirinchan.Boards.BoardRecord
  alias Eirinchan.IpAccessAuth
  alias Eirinchan.Moderation.PostEvent
  alias Eirinchan.Posts
  alias Eirinchan.Posts.ThreadLookup, as: PostsThreadLookup
  alias Eirinchan.Posts.Post
  alias Eirinchan.Posts.PostFile
  alias Eirinchan.Repo
  alias Eirinchan.Runtime.Config
  alias Eirinchan.Uploads

  @deleted_file_sentinel "deleted"

  @spec moderate_delete_post(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, map()} | {:error, :post_not_found | Ecto.Changeset.t()}
  def moderate_delete_post(%BoardRecord{} = board, post_id, opts \\ []) do
    Eirinchan.MediaMutation.with_post(
      board,
      post_id,
      Keyword.get(opts, :repo, Repo),
      fn ->
        do_moderate_delete_post(board, post_id, opts)
      end,
      :post_not_found
    )
  end

  defp do_moderate_delete_post(board, post_id, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())

    with {:ok, post} <- Posts.get_post(board, post_id, repo: repo) do
      delete_selected(board, post, repo, config)
    else
      _ -> {:error, :post_not_found}
    end
  end

  defp delete_selected(board, post, repo, config) do
    with file_paths <- post_delete_file_paths(post, repo),
         {:ok, _deleted_post} <- repo.delete(post) do
      _ = Posts.recalculate_thread_bump(board, post.thread_id, config: config, repo: repo)
      _ = Posts.sync_thread_metrics(board, post.thread_id, repo: repo)
      Enum.each(file_paths, &Uploads.remove/1)

      result =
        if is_nil(post.thread_id) do
          _ = Build.rebuild_after_delete(board, {:thread, post}, config: config, repo: repo)

          %{
            deleted_post_id: post.public_id || post.id,
            thread_id: post.public_id || post.id,
            thread_deleted: true
          }
        else
          _ =
            Build.rebuild_after_delete(board, {:reply, post.thread_id},
              config: config,
              repo: repo
            )

          %{
            deleted_post_id: post.public_id || post.id,
            thread_id: thread_public_id(repo, post),
            thread_deleted: false
          }
        end

      {:ok, result}
    else
      _ -> {:error, :post_not_found}
    end
  end

  @spec moderate_delete_posts_by_ip(BoardRecord.t() | [BoardRecord.t()], String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def moderate_delete_posts_by_ip(board_or_boards, ip_subnet, opts \\ [])

  def moderate_delete_posts_by_ip(%BoardRecord{} = board, ip_subnet, opts) do
    moderate_delete_posts_by_ip([board], ip_subnet, opts)
  end

  def moderate_delete_posts_by_ip(boards, ip_subnet, opts) when is_list(boards) do
    repo = Keyword.get(opts, :repo, Repo)
    config_by_board = Keyword.get(opts, :config_by_board, %{})
    normalized_ip = normalize_request_ip(ip_subnet)
    board_ids = Enum.map(boards, & &1.id)

    posts =
      if is_nil(normalized_ip) do
        []
      else
        repo.all(
          from post in Post,
            where: post.board_id in ^board_ids and post.ip_subnet == ^normalized_ip,
            order_by: [desc_nulls_last: post.thread_id, desc: post.id]
        )
      end

    boards_by_id = Map.new(boards, &{&1.id, &1})
    {deleted, skipped} =
      Enum.split_with(posts, fn selected ->
        board = Map.fetch!(boards_by_id, selected.board_id)
        config = config_by_board[board.id] || opts[:config] || Config.compose()

        result = Eirinchan.MediaMutation.with_thread(selected.thread_id || selected.id, fn ->
          with {:ok, current} <- Posts.get_post_by_internal_id(board, selected.id, repo: repo),
               true <- current.thread_id == selected.thread_id and current.ip_subnet == normalized_ip do
            delete_selected(board, current, repo, config)
          end
        end)
        match?({:ok, _}, result)
      end)

    {:ok,
     %{
       skipped_count: length(skipped),
       deleted_post_ids: Enum.map(deleted, & &1.id),
       deleted_threads: deleted |> Enum.filter(&is_nil(&1.thread_id)) |> Enum.map(& &1.id),
       count: length(deleted),
       board_ids: deleted |> Enum.map(& &1.board_id) |> Enum.uniq() |> Enum.sort()
     }}
  end

  @spec delete_post_files(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def delete_post_files(%BoardRecord{} = board, post_id, opts \\ []) do
    Eirinchan.MediaMutation.with_post(board, post_id, Keyword.get(opts, :repo, Repo), fn ->
      do_delete_post_files(board, post_id, opts)
    end)
  end

  defp do_delete_post_files(board, post_id, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())

    with {:ok, post} <- Posts.get_post(board, post_id, repo: repo) do
      file_paths = attached_file_delete_paths(post)

      case repo.transaction(fn -> mark_post_files_deleted!(post, repo) end) do
        {:ok, updated_post} ->
          Enum.each(file_paths, &Uploads.remove/1)

          _ =
            Posts.sync_thread_metrics(board, updated_post.thread_id || updated_post.id,
              repo: repo
            )

          _ = Build.rebuild_after_post_update(board, updated_post, config: config, repo: repo)
          {:ok, updated_post}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @doc "Bans a post's subnet and atomically records/removes its attachment metadata."
  def ban_subnet_and_delete_files(%BoardRecord{} = board, post_id, moderator, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    Eirinchan.MediaMutation.with_post(board, post_id, repo, fn ->
      with {:ok, post} <- Posts.get_post(board, post_id, repo: repo) do
        do_ban_subnet_and_delete_files(board, post, moderator, opts)
      end
    end)
  end

  defp do_ban_subnet_and_delete_files(board, original, moderator, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())

    result =
      repo.transaction(fn ->
        post =
          repo.one(from p in Post, where: p.id == ^original.id, lock: "FOR UPDATE") ||
            repo.rollback(:not_found)

        post = repo.preload(post, :extra_files, force: true)

        if post.ip_subnet in [nil, ""], do: repo.rollback(:missing_ip)

        subnet =
          case IpAccessAuth.subnet_for_ip(post.ip_subnet) do
            {:ok, subnet} -> subnet
            {:error, reason} -> repo.rollback(reason)
          end

        ban =
          Bans.create_ban(
            %{
              board_id: nil,
              mod_user_id: moderator.id,
              ip_subnet: subnet,
              cookie_ref: post.cookie_ref,
              reason:
                "Subnet ban from post control on /#{board.uri}/ No. #{post.public_id || post.id}",
              active: true
            },
            repo: repo
          )
          |> unwrap_moderation_result!(repo)

        files =
          [{0, post} | Enum.map(post.extra_files, &{&1.position, &1})]
          |> Enum.filter(fn {_position, file} -> path_present?(file.file_path) end)
          |> Enum.sort_by(&elem(&1, 0))
          |> Enum.map(fn {position, file} ->
            file |> Map.take([:file_name, :file_md5, :file_size]) |> Map.put(:position, position)
          end)

        evidence = Eirinchan.AccessList.evidence_for_post(post, config, repo: repo)

        age_at_ban =
          if evidence.authenticated_at,
            do: max(DateTime.diff(DateTime.utc_now(), evidence.authenticated_at, :second), 0)

        event =
          %PostEvent{}
          |> PostEvent.changeset(
            %{
              action: "ban24",
              mod_user_id: moderator.id,
              ban_id: ban.id,
              post_id: post.id,
              public_post_id: post.public_id || post.id,
              board_uri: board.uri,
              ip_subnet: post.ip_subnet,
              banned_subnet: subnet,
              file_count: length(files),
              files: files
            }
            |> Map.merge(evidence)
            |> Map.put(:auth_age_at_ban_seconds, age_at_ban)
            |> Map.put(:user_agent, post.user_agent)
          )
          |> repo.insert()
          |> unwrap_moderation_result!(repo)

        paths = if files == [], do: [], else: attached_file_delete_paths(post)
        updated = if files == [], do: post, else: mark_post_files_deleted!(post, repo)
        %{ban: ban, event: event, post: updated, file_paths: paths}
      end)

    case result do
      {:ok, %{post: post, file_paths: paths} = result} ->
        # Never remove bytes or publish rebuilt pages until the ban, evidence,
        # and deleted-file markers have all committed successfully.
        if paths != [] do
          Enum.each(paths, &Uploads.remove/1)
          _ = Posts.sync_thread_metrics(board, post.thread_id || post.id, repo: repo)
          _ = Build.rebuild_after_post_update(board, post, config: config, repo: repo)
        end

        {:ok, Map.delete(result, :file_paths)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp unwrap_moderation_result!({:ok, value}, _repo), do: value
  defp unwrap_moderation_result!({:error, reason}, repo), do: repo.rollback(reason)

  defp mark_post_files_deleted!(post, repo) do
    with {:ok, updated_post} <-
           post |> Post.create_changeset(deleted_file_attrs(post)) |> repo.update(),
         :ok <- mark_extra_files_deleted(post.id, repo) do
      repo.preload(updated_post, :extra_files, force: true)
    else
      {:error, reason} -> repo.rollback(reason)
    end
  end

  def null_all_post_ips(opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    {count, _} =
      from(post in Post, where: not is_nil(post.ip_subnet))
      |> repo.update_all(set: [ip_subnet: nil])

    {:ok, count}
  end

  @spec delete_post_file(BoardRecord.t(), String.t() | integer(), non_neg_integer(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def delete_post_file(%BoardRecord{} = board, post_id, file_index, opts \\ []) do
    Eirinchan.MediaMutation.with_post(board, post_id, Keyword.get(opts, :repo, Repo), fn ->
      do_delete_post_file(board, post_id, file_index, opts)
    end)
  end

  defp do_delete_post_file(board, post_id, file_index, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())

    with {:ok, post} <- Posts.get_post(board, post_id, repo: repo),
         {:ok, normalized_index} <- normalize_file_index(file_index),
         {:ok, updated_post, file_paths} <- delete_single_post_file(post, normalized_index, repo) do
      Enum.each(file_paths, &Uploads.remove/1)
      _ = Posts.sync_thread_metrics(board, updated_post.thread_id || updated_post.id, repo: repo)
      _ = Build.rebuild_after_post_update(board, updated_post, config: config, repo: repo)
      {:ok, updated_post}
    else
      {:error, :invalid_file_index} -> {:error, :not_found}
      other -> other
    end
  end

  @spec spoilerize_post_files(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def spoilerize_post_files(%BoardRecord{} = board, post_id, opts \\ []) do
    Eirinchan.MediaMutation.with_post(board, post_id, Keyword.get(opts, :repo, Repo), fn ->
      do_spoilerize_post_files(board, post_id, opts)
    end)
  end

  defp do_spoilerize_post_files(board, post_id, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())

    with {:ok, post} <- Posts.get_post(board, post_id, repo: repo),
         {:ok, updated_post} <- spoiler_post_files(board, post, :all, config, repo) do
      _ = Posts.sync_thread_metrics(board, updated_post.thread_id || updated_post.id, repo: repo)
      _ = Build.rebuild_after_post_update(board, updated_post, config: config, repo: repo)
      {:ok, updated_post}
    end
  end

  @spec spoilerize_post_file(
          BoardRecord.t(),
          String.t() | integer(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def spoilerize_post_file(%BoardRecord{} = board, post_id, file_index, opts \\ []) do
    Eirinchan.MediaMutation.with_post(board, post_id, Keyword.get(opts, :repo, Repo), fn ->
      do_spoilerize_post_file(board, post_id, file_index, opts)
    end)
  end

  defp do_spoilerize_post_file(board, post_id, file_index, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())

    with {:ok, post} <- Posts.get_post(board, post_id, repo: repo),
         {:ok, normalized_index} <- normalize_file_index(file_index),
         {:ok, updated_post} <- spoiler_post_files(board, post, normalized_index, config, repo) do
      _ = Posts.sync_thread_metrics(board, updated_post.thread_id || updated_post.id, repo: repo)
      _ = Build.rebuild_after_post_update(board, updated_post, config: config, repo: repo)
      {:ok, updated_post}
    else
      {:error, :invalid_file_index} -> {:error, :not_found}
      other -> other
    end
  end

  @spec move_thread(BoardRecord.t(), String.t() | integer(), BoardRecord.t(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | :upload_failed | Ecto.Changeset.t()}
  def move_thread(source_board, thread_id, target_board, opts \\ []) do
    Eirinchan.MediaMutation.with_post(
      source_board,
      thread_id,
      Keyword.get(opts, :repo, Repo),
      fn ->
        do_move_thread(source_board, thread_id, target_board, opts)
      end
    )
  end

  defp do_move_thread(
         %BoardRecord{} = source_board,
         thread_id,
         %BoardRecord{} = target_board,
         opts
       ) do
    repo = Keyword.get(opts, :repo, Repo)

    source_config =
      Keyword.get(opts, :source_config, Keyword.get(opts, :config, Config.compose()))

    target_config = Keyword.get(opts, :target_config, source_config)

    with {:ok, [thread | replies]} <- Posts.get_thread(source_board, thread_id, repo: repo) do
      posts = [thread | replies]
      file_moves = move_file_operations(posts, source_board, target_board)

      case apply_file_moves(file_moves) do
        :ok ->
          case repo.transaction(fn ->
                 {:ok, locked_target_board} = lock_board(repo, target_board.id)

                 {public_ids_by_post_id, _updated_target_board} =
                   allocate_public_ids!(repo, locked_target_board, posts)

                 updated_posts =
                   Enum.reduce_while(posts, [], fn post, acc ->
                     attrs = %{
                       board_id: target_board.id,
                       public_id: Map.fetch!(public_ids_by_post_id, post.id),
                       file_path: remap_board_path(post.file_path, source_board, target_board),
                       thumb_path: remap_board_path(post.thumb_path, source_board, target_board)
                     }

                     with {:ok, updated_post} <-
                            post |> Post.create_changeset(attrs) |> repo.update(),
                          :ok <- move_extra_files(post, source_board, target_board, repo) do
                       {:cont, [updated_post | acc]}
                     else
                       {:error, reason} -> {:halt, repo.rollback(reason)}
                     end
                   end)

                 Enum.each(updated_posts, fn updated_post ->
                   case Posts.replace_citations(target_board, updated_post, repo) do
                     :ok -> :ok
                     {:error, reason} -> repo.rollback(reason)
                   end
                 end)

                 Enum.find(updated_posts, &is_nil(&1.thread_id))
               end) do
            {:ok, moved_thread} ->
              _ = Posts.sync_thread_metrics(target_board, moved_thread.id, repo: repo)

              _ =
                Build.rebuild_after_delete(source_board, {:thread, thread},
                  config: source_config,
                  repo: repo
                )

              _ =
                Build.rebuild_after_post(target_board, moved_thread,
                  config: target_config,
                  repo: repo
                )

              {:ok, repo.preload(moved_thread, :extra_files, force: true)}

            {:error, reason} ->
              _ = reverse_file_moves(file_moves)
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec move_reply(
          BoardRecord.t(),
          String.t() | integer(),
          BoardRecord.t(),
          String.t() | integer(),
          keyword()
        ) ::
          {:ok, Post.t()} | {:error, :not_found | :upload_failed | Ecto.Changeset.t()}
  def move_reply(source_board, post_id, target_board, target_thread_id, opts \\ []) do
    Eirinchan.MediaMutation.with_post(source_board, post_id, Keyword.get(opts, :repo, Repo), fn ->
      do_move_reply(source_board, post_id, target_board, target_thread_id, opts)
    end)
  end

  defp do_move_reply(
         %BoardRecord{} = source_board,
         post_id,
         %BoardRecord{} = target_board,
         target_thread_id,
         opts
       ) do
    repo = Keyword.get(opts, :repo, Repo)

    source_config =
      Keyword.get(opts, :source_config, Keyword.get(opts, :config, Config.compose()))

    target_config = Keyword.get(opts, :target_config, source_config)

    with {:ok, reply} <- Posts.get_post(source_board, post_id, repo: repo),
         false <- is_nil(reply.thread_id),
         {:ok, target_thread} <-
           PostsThreadLookup.fetch_thread(target_board, target_thread_id, repo) do
      file_moves = move_file_operations([reply], source_board, target_board)

      case apply_file_moves(file_moves) do
        :ok ->
          case repo.transaction(fn ->
                 {:ok, locked_target_board} = lock_board(repo, target_board.id)

                 {public_ids_by_post_id, _updated_target_board} =
                   allocate_public_ids!(repo, locked_target_board, [reply])

                 attrs = %{
                   board_id: target_board.id,
                   thread_id: target_thread.id,
                   public_id: Map.fetch!(public_ids_by_post_id, reply.id),
                   file_path: remap_board_path(reply.file_path, source_board, target_board),
                   thumb_path: remap_board_path(reply.thumb_path, source_board, target_board)
                 }

                 with {:ok, updated_reply} <-
                        reply |> Post.create_changeset(attrs) |> repo.update(),
                      :ok <- move_extra_files(reply, source_board, target_board, repo),
                      :ok <- Posts.replace_citations(target_board, updated_reply, repo) do
                   updated_reply
                 else
                   {:error, reason} -> repo.rollback(reason)
                 end
               end) do
            {:ok, moved_reply} ->
              _ = Posts.sync_thread_metrics(source_board, reply.thread_id, repo: repo)
              _ = Posts.sync_thread_metrics(target_board, target_thread.id, repo: repo)

              _ =
                Build.rebuild_after_delete(source_board, {:reply, reply.thread_id},
                  config: source_config,
                  repo: repo
                )

              _ =
                Build.rebuild_after_post(target_board, moved_reply,
                  config: target_config,
                  repo: repo
                )

              {:ok, repo.preload(moved_reply, :extra_files, force: true)}

            {:error, reason} ->
              _ = reverse_file_moves(file_moves)
              {:error, reason}
          end

        {:error, reason} ->
          {:error, reason}
      end
    else
      true -> {:error, :not_found}
      {:error, :thread_not_found} -> {:error, :not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  defp normalize_file_index(file_index) when is_integer(file_index) and file_index >= 0,
    do: {:ok, file_index}

  defp normalize_file_index(file_index) when is_binary(file_index) do
    case Integer.parse(file_index) do
      {parsed, ""} when parsed >= 0 -> {:ok, parsed}
      _ -> {:error, :invalid_file_index}
    end
  end

  defp normalize_file_index(_), do: {:error, :invalid_file_index}

  defp normalize_request_ip({a, b, c, d}), do: Enum.join([a, b, c, d], ".")

  defp normalize_request_ip({a, b, c, d, e, f, g, h}) do
    [a, b, c, d, e, f, g, h]
    |> Enum.map(&Integer.to_string(&1, 16))
    |> Enum.join(":")
  end

  defp normalize_request_ip(ip) when is_binary(ip), do: String.trim(ip)
  defp normalize_request_ip(_ip), do: nil

  defp thread_public_id(repo, %Post{thread_id: thread_id}) when is_integer(thread_id) do
    case repo.get(Post, thread_id) do
      %Post{public_id: public_id} when is_integer(public_id) -> public_id
      _ -> thread_id
    end
  end

  defp lock_board(repo, board_id) do
    case repo.one(
           from board_record in BoardRecord,
             where: board_record.id == ^board_id,
             lock: "FOR UPDATE"
         ) do
      %BoardRecord{} = board -> {:ok, board}
      _ -> {:error, :board_not_found}
    end
  end

  defp allocate_public_ids!(repo, %BoardRecord{} = board, posts) do
    start_public_id = board.next_public_post_id || 1

    public_ids_by_post_id =
      posts
      |> Enum.with_index()
      |> Map.new(fn {post, offset} -> {post.id, start_public_id + offset} end)

    next_public_post_id = start_public_id + length(posts)

    {:ok, updated_board} =
      board
      |> Ecto.Changeset.change(next_public_post_id: next_public_post_id)
      |> repo.update()

    {public_ids_by_post_id, updated_board}
  end

  defp delete_single_post_file(%Post{} = post, file_index, repo) do
    extra = extra_files_for_post(post, repo)

    cond do
      file_index == 0 and path_present?(post.file_path) ->
        delete_primary_post_file(post, extra, repo)

      file_index > 0 ->
        delete_extra_post_file(post, extra, file_index, repo)

      true ->
        {:error, :not_found}
    end
  end

  defp spoiler_post_files(board, post, selection, config, repo) do
    files = Enum.sort_by(post.extra_files, & &1.position)

    with {:ok, targets} <- spoiler_targets(post, files, selection),
         {:ok, prepared} <- prepare_spoiler_targets(board, targets, config) do
      result =
        try do
          repo.transaction(fn ->
            publish_spoiler_targets(board, post, files, prepared, selection, repo)
          end)
        catch
          kind, reason ->
            cleanup_spoiler_targets(prepared)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      case result do
        {:ok, updated_post} ->
          retire_spoiler_sources(prepared, repo)
          {:ok, updated_post}

        {:error, reason} ->
          cleanup_spoiler_targets(prepared)
          {:error, reason}
      end
    end
  end

  defp retire_spoiler_sources(prepared, repo) do
    paths =
      for {_kind, _id, original, candidate} <- prepared,
          is_binary(original) and original != candidate,
          do: original

    paths = Enum.uniq(paths)

    unless paths == [] do
      # Legacy records can share a thumbnail path, or use the same path for
      # source and thumbnail. Never remove a file still referenced by either.
      referenced =
        repo.all(
          from post in Post,
            where: post.file_path in ^paths or post.thumb_path in ^paths,
            select: {post.file_path, post.thumb_path}
        ) ++
          repo.all(
            from file in PostFile,
              where: file.file_path in ^paths or file.thumb_path in ^paths,
              select: {file.file_path, file.thumb_path}
          )

      live = referenced |> Enum.flat_map(&Tuple.to_list/1) |> MapSet.new()
      Enum.each(paths, fn path -> unless MapSet.member?(live, path), do: Uploads.remove(path) end)
    end
  rescue
    _ ->
      # Publication already committed. Cleanup failure must not remove the
      # newly-published variants or turn a safe thumbnail into a broken one.
      Logger.warning("Superseded spoiler thumbnail cleanup was deferred")
      :ok
  end

  defp spoiler_targets(post, files, :all) do
    primary = if has_primary_file?(post), do: [{:post, post}], else: []
    {:ok, primary ++ Enum.map(files, &{:extra, &1})}
  end

  defp spoiler_targets(post, _files, 0) do
    if path_present?(post.file_path), do: {:ok, [{:post, post}]}, else: {:error, :not_found}
  end

  defp spoiler_targets(_post, files, index) when index > 0 do
    case Enum.find(files, &(&1.position == index)) do
      nil -> {:error, :not_found}
      file -> {:ok, [{:extra, file}]}
    end
  end

  defp prepare_spoiler_targets(board, targets, config) do
    Enum.reduce_while(targets, {:ok, []}, fn {kind, file}, {:ok, prepared} ->
      result =
        try do
          if file.spoiler do
            {:ok, file.thumb_path}
          else
            Uploads.prepare_spoiler_thumbnail(board.uri, file.thumb_path, config)
          end
        catch
          kind, reason ->
            cleanup_spoiler_targets(prepared)
            :erlang.raise(kind, reason, __STACKTRACE__)
        end

      case result do
        {:ok, path} ->
          {:cont, {:ok, [{kind, file.id, file.thumb_path, path} | prepared]}}

        {:error, reason} ->
          cleanup_spoiler_targets(prepared)
          {:halt, {:error, reason}}
      end
    end)
  end

  defp cleanup_spoiler_targets(prepared) do
    Enum.each(prepared, fn {_kind, _id, original, candidate} ->
      if is_binary(candidate) and candidate != original, do: Uploads.remove(candidate)
    end)
  end

  defp publish_spoiler_targets(board, original, original_files, prepared, selection, repo) do
    locked =
      repo.one(
        from post in Post,
          where: post.id == ^original.id and post.board_id == ^board.id,
          lock: "FOR UPDATE"
      ) || repo.rollback(:not_found)

    locked_files =
      repo.all(
        from file in PostFile,
          where: file.post_id == ^original.id,
          order_by: file.position,
          lock: "FOR UPDATE"
      )

    if spoiler_snapshot(locked, locked_files) != spoiler_snapshot(original, original_files) do
      repo.rollback(:stale_media)
    end

    if selection == :all and not has_primary_file?(locked) and locked.spoiler do
      case locked |> Post.create_changeset(%{spoiler: false}) |> repo.update() do
        {:ok, _} -> :ok
        {:error, reason} -> repo.rollback(reason)
      end
    end

    Enum.each(prepared, fn
      {:post, _id, _old, path} ->
        case locked
             |> Post.create_changeset(%{spoiler: true, thumb_path: path})
             |> repo.update() do
          {:ok, _} -> :ok
          {:error, reason} -> repo.rollback(reason)
        end

      {:extra, id, _old, path} ->
        file = Enum.find(locked_files, &(&1.id == id)) || repo.rollback(:stale_media)

        case file
             |> PostFile.create_changeset(%{spoiler: true, thumb_path: path})
             |> repo.update() do
          {:ok, _} -> :ok
          {:error, reason} -> repo.rollback(reason)
        end
    end)

    repo.get!(Post, locked.id) |> repo.preload(:extra_files, force: true)
  end

  defp spoiler_snapshot(post, files) do
    {
      Map.take(post, [:id, :board_id, :file_path, :thumb_path, :spoiler]),
      files
      |> Enum.sort_by(& &1.position)
      |> Enum.map(&Map.take(&1, [:id, :position, :file_path, :thumb_path, :spoiler]))
    }
  end

  defp delete_primary_post_file(%Post{} = post, [], repo) do
    file_paths = primary_file_delete_paths(post)

    case repo.transaction(fn ->
           case post |> Post.create_changeset(deleted_file_attrs(post)) |> repo.update() do
             {:ok, updated_post} -> repo.preload(updated_post, :extra_files, force: true)
             {:error, reason} -> repo.rollback(reason)
           end
         end) do
      {:ok, updated_post} -> {:ok, updated_post, file_paths}
      {:error, reason} -> {:error, reason}
    end
  end

  defp delete_primary_post_file(%Post{} = post, [_promotion | _rest], repo) do
    file_paths = primary_file_delete_paths(post)

    case repo.transaction(fn ->
           case post |> Post.create_changeset(deleted_file_attrs(post)) |> repo.update() do
             {:ok, updated_post} ->
               repo.preload(updated_post, :extra_files, force: true)

             {:error, reason} ->
               repo.rollback(reason)
           end
         end) do
      {:ok, updated_post} -> {:ok, updated_post, file_paths}
      {:error, reason} -> {:error, reason}
    end
  end

  defp delete_extra_post_file(%Post{} = post, extra_files, file_index, repo) do
    case Enum.find(extra_files, &(&1.position == file_index)) do
      nil ->
        {:error, :not_found}

      target ->
        file_paths = file_delete_paths(target)

        case repo.transaction(fn ->
               case target
                    |> PostFile.create_changeset(deleted_file_attrs(target))
                    |> repo.update() do
                 {:ok, _updated_file} ->
                   repo.preload(post, :extra_files, force: true)

                 {:error, reason} ->
                   repo.rollback(reason)
               end
             end) do
          {:ok, updated_post} -> {:ok, updated_post, file_paths}
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp deleted_file_attrs(file_like) do
    %{
      file_name: Map.get(file_like, :file_name),
      file_path: @deleted_file_sentinel,
      thumb_path: nil,
      file_size: Map.get(file_like, :file_size),
      file_type: Map.get(file_like, :file_type),
      file_md5: Map.get(file_like, :file_md5),
      image_width: Map.get(file_like, :image_width),
      image_height: Map.get(file_like, :image_height),
      spoiler: false
    }
  end

  defp mark_extra_files_deleted(post_id, repo) do
    post_files =
      repo.all(
        from post_file in PostFile,
          where: post_file.post_id == ^post_id
      )

    Enum.reduce_while(post_files, :ok, fn post_file, :ok ->
      case post_file
           |> PostFile.create_changeset(deleted_file_attrs(post_file))
           |> repo.update() do
        {:ok, _updated_post_file} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp extra_files_for_post(%Post{} = post, repo) do
    post
    |> repo.preload(:extra_files, force: true)
    |> Map.get(:extra_files)
    |> Enum.sort_by(& &1.position)
  end

  defp primary_file_delete_paths(%Post{} = post) do
    [post.file_path, post.thumb_path]
    |> Enum.filter(&path_present?/1)
  end

  defp attached_file_delete_paths(post) do
    primary_file_delete_paths(post) ++ Enum.flat_map(post.extra_files, &file_delete_paths/1)
  end

  defp file_delete_paths(file) do
    [file.file_path, file.thumb_path]
    |> Enum.filter(&path_present?/1)
  end

  defp path_present?(value) when is_binary(value) do
    trimmed = String.trim(value)
    trimmed != "" and trimmed != @deleted_file_sentinel
  end

  defp path_present?(value), do: not is_nil(value)

  defp post_delete_file_paths(%Post{thread_id: nil, id: thread_id} = thread, repo) do
    reply_paths =
      repo.all(
        from post in Post,
          where: post.thread_id == ^thread_id,
          select: {post.file_path, post.thumb_path}
      )

    extra_paths =
      repo.all(
        from post_file in PostFile,
          join: post in Post,
          on: post_file.post_id == post.id,
          where: post.id == ^thread_id or post.thread_id == ^thread_id,
          select: {post_file.file_path, post_file.thumb_path}
      )

    [
      thread.file_path,
      thread.thumb_path
      | Enum.flat_map(reply_paths ++ extra_paths, fn {file_path, thumb_path} ->
          [file_path, thumb_path]
        end)
    ]
    |> Enum.filter(&path_present?/1)
  end

  defp post_delete_file_paths(%Post{} = post, repo) do
    extra_paths =
      repo.all(
        from post_file in PostFile,
          where: post_file.post_id == ^post.id,
          select: {post_file.file_path, post_file.thumb_path}
      )

    [
      post.file_path,
      post.thumb_path
      | Enum.flat_map(extra_paths, fn {file_path, thumb_path} -> [file_path, thumb_path] end)
    ]
    |> Enum.filter(&path_present?/1)
  end

  defp has_primary_file?(%Post{file_path: file_path}) when is_binary(file_path),
    do: file_path != "" and file_path != @deleted_file_sentinel

  defp has_primary_file?(_post), do: false

  defp extra_files(%{extra_files: %Ecto.Association.NotLoaded{}}), do: []
  defp extra_files(%{extra_files: files}) when is_list(files), do: files
  defp extra_files(_post), do: []

  defp move_extra_files(post, source_board, target_board, repo) do
    Enum.reduce_while(extra_files(post), :ok, fn post_file, :ok ->
      attrs = %{
        file_path: remap_board_path(post_file.file_path, source_board, target_board),
        thumb_path: remap_board_path(post_file.thumb_path, source_board, target_board)
      }

      case post_file |> PostFile.create_changeset(attrs) |> repo.update() do
        {:ok, _updated_post_file} -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp move_file_operations(posts, source_board, target_board) do
    posts
    |> Enum.flat_map(fn post ->
      primary_moves = [
        {post.file_path, remap_board_path(post.file_path, source_board, target_board)},
        {post.thumb_path, remap_board_path(post.thumb_path, source_board, target_board)}
      ]

      extra_moves =
        post
        |> extra_files()
        |> Enum.flat_map(fn post_file ->
          [
            {post_file.file_path,
             remap_board_path(post_file.file_path, source_board, target_board)},
            {post_file.thumb_path,
             remap_board_path(post_file.thumb_path, source_board, target_board)}
          ]
        end)

      primary_moves ++ extra_moves
    end)
    |> Enum.uniq()
    |> Enum.reject(fn {source, destination} ->
      is_nil(source) or is_nil(destination) or source == destination
    end)
  end

  defp apply_file_moves(file_moves) do
    Enum.reduce_while(file_moves, {:ok, []}, fn {source, destination}, {:ok, moved} ->
      case Uploads.relocate(source, destination) do
        :ok -> {:cont, {:ok, [{source, destination} | moved]}}
        {:error, reason} -> {:halt, {:error, reason, moved}}
      end
    end)
    |> case do
      {:ok, _moved} ->
        :ok

      {:error, reason, moved} ->
        _ = reverse_file_moves(moved)
        {:error, reason}
    end
  end

  defp reverse_file_moves(file_moves) do
    Enum.each(file_moves, fn {source, destination} ->
      _ = Uploads.relocate(destination, source)
    end)

    :ok
  end

  defp remap_board_path(nil, _source_board, _target_board), do: nil

  defp remap_board_path(path, %BoardRecord{uri: source_uri}, %BoardRecord{uri: target_uri})
       when is_binary(path) do
    String.replace_prefix(path, "/#{source_uri}/", "/#{target_uri}/")
  end
end
