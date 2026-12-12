defmodule Eirinchan.Posts do
  @moduledoc """
  Minimal posting pipeline for OP and reply creation.
  """

  import Ecto.Query, only: [from: 2, subquery: 1]

  alias Eirinchan.Antispam
  alias Eirinchan.Build
  alias Eirinchan.Boards
  alias Eirinchan.Boards.{Board, BoardRecord}
  alias Eirinchan.EmojiShortcodes
  alias Eirinchan.Posts.Cite
  alias Eirinchan.Posts.Email, as: PostsEmail
  alias Eirinchan.Posts.Flags, as: PostsFlags
  alias Eirinchan.Posts.Metadata, as: PostsMetadata
  alias Eirinchan.Posts.PublicIds
  alias Eirinchan.Posts.RequestGuards, as: PostsRequestGuards
  alias Eirinchan.Posts.ThreadLookup, as: PostsThreadLookup
  alias Eirinchan.Posts.Validation, as: PostsValidation
  alias Eirinchan.Posts.Moderation, as: PostsModeration
  alias Eirinchan.Posts.NntpReference
  alias Eirinchan.Posts.Post
  alias Eirinchan.Posts.PostFile
  alias Eirinchan.Posts.Persistence, as: PostsPersistence
  alias Eirinchan.Posts.Pruning, as: PostsPruning
  alias Eirinchan.Posts.UploadPreparation, as: PostsUploadPreparation
  alias Eirinchan.Pagination
  alias Eirinchan.Repo
  alias Eirinchan.Runtime.Config
  alias Eirinchan.Settings
  alias Eirinchan.ThreadPaths
  alias Eirinchan.Uploads
  alias Eirinchan.LogSystem
  alias Eirinchan.ModerationLog
  alias EirinchanWeb.FragmentCache

  @slow_post_log_ms 750

  @doc "Creates a post from untrusted public form input; internal metadata is always derived."
  def create_public_post(%BoardRecord{} = board, attrs, opts \\ []) do
    config = Keyword.get(opts, :config, Config.compose())
    attrs = attrs |> normalize_attrs() |> Eirinchan.Posts.PublicInput.filter(config)
    create_post(board, attrs, Keyword.put(opts, :config, config))
  end

  @doc """
  Trusted application posting pipeline. Callers may supply internal metadata.
  Public request handlers must use `create_public_post/3` instead.
  """

  @spec create_post(BoardRecord.t(), map(), keyword()) ::
          {:ok, Post.t(), map()}
          | {:error,
             :thread_not_found
             | :invalid_post_mode
             | :invalid_referer
             | :invalid_embed
             | :ipaccess
             | :ipaccess_imagelim
             | :dnsbl
             | :antispam
             | :too_many_threads
             | :toomanylinks
             | :toomanycites
             | :toomanycross
             | :invalid_captcha
             | :banned
             | :cite_insert_failed
             | :board_locked
             | :thread_locked
             | :body_required
             | :body_too_long
             | :name_too_long
             | :email_too_long
             | :subject_too_long
             | :embed_too_long
             | :password_too_long
             | :too_many_lines
             | :invalid_user_flag
             | :reply_hard_limit
             | :image_hard_limit
             | :invalid_image
             | :image_too_large
             | :duplicate_post
             | :duplicate_thread
             | :duplicate_file
             | :sample_filename
             | :file_required
             | :invalid_video
             | :invalid_file_type
             | :mime_exploit
             | :file_too_large
             | :access_list
             | :media_busy
             | :upload_failed}
          | {:error, Ecto.Changeset.t()}
  def create_post(%BoardRecord{} = board, attrs, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())
    request = Keyword.get(opts, :request, %{})
    upload_preparer = Keyword.get(opts, :upload_preparer, PostsUploadPreparation)
    attrs = normalize_attrs(attrs)

    upload_attempt? =
      PostsUploadPreparation.has_upload?(attrs) or
        PostsUploadPreparation.remote_upload_requested?(attrs)

    thread_param = blank_to_nil(Map.get(attrs, "thread"))
    op? = is_nil(thread_param)
    total_started_at = System.monotonic_time(:microsecond)

    with {:ok, attrs} <- PostsUploadPreparation.normalize_embed(attrs, config) do
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

      {request_guards_us, request_guards_result} =
        timed(fn ->
          with :ok <- PostsRequestGuards.validate_post_button(op?, attrs, config),
               :ok <- PostsRequestGuards.validate_referer(request, config, board),
               :ok <- PostsRequestGuards.validate_hidden_input(attrs, config, request, board),
               :ok <-
                 PostsRequestGuards.validate_antispam_question(op?, attrs, config, request, board),
               :ok <-
                 PostsRequestGuards.validate_captcha(attrs, config, request, board, op?,
                   repo: repo
                 ),
               :ok <- PostsRequestGuards.validate_board_lock(config, request, board) do
            :ok
          end
        end)

      {thread_lookup_us, thread_result} =
        timed_continue(request_guards_result, fn ->
          if op? do
            {:ok, %{attrs: attrs, thread: nil}}
          else
            case PostsThreadLookup.fetch_thread(board, thread_param, repo) do
              {:ok, thread} -> {:ok, %{attrs: attrs, thread: thread}}
              error -> error
            end
          end
        end)

      {thread_guard_us, thread_guard_result} =
        timed_continue(thread_result, fn %{thread: thread} = context ->
          case PostsRequestGuards.validate_thread_lock(thread, request, board) do
            :ok -> {:ok, context}
            error -> error
          end
        end)

      {validation_base_us, validation_base_result} =
        timed_continue(thread_guard_result, fn %{attrs: attrs} = context ->
          with :ok <- PostsValidation.validate_body(op?, attrs, config),
               :ok <- PostsValidation.validate_body_limits(attrs, config),
               {:ok, _poll} <- Eirinchan.Polls.Command.parse(Map.get(attrs, "body")) do
            {:ok, context}
          end
        end)

      {abuse_guards_us, abuse_guards_result} =
        timed_continue(validation_base_result, fn %{attrs: attrs} = context ->
          with :ok <- PostsRequestGuards.validate_ipaccess(attrs, request, config, board),
               :ok <- PostsRequestGuards.validate_ban(attrs, request, board, config) do
            {:ok, context}
          end
        end)

      {dnsbl_us, dnsbl_result} =
        timed_continue(abuse_guards_result, fn %{attrs: attrs} = context ->
          case PostsRequestGuards.validate_dnsbl(attrs, request, config) do
            :ok -> {:ok, context}
            error -> error
          end
        end)

      {upload_preflight_us, upload_preflight_result} =
        timed_continue(dnsbl_result, fn %{attrs: attrs} = context ->
          with :ok <- PostsValidation.validate_upload_preflight(op?, attrs, config, request),
               :ok <-
                 PostsRequestGuards.validate_ipaccess_time(attrs, request, config, repo: repo) do
            {:ok, context}
          end
        end)

      {metadata_us, metadata_result} =
        timed_continue(upload_preflight_result, fn %{attrs: attrs, thread: thread} ->
          case normalize_post_metadata(attrs, config, request, op?) do
            {:ok, normalized_attrs} -> {:ok, %{attrs: normalized_attrs, thread: thread}}
            error -> error
          end
        end)

      {antispam_us, antispam_result} =
        timed_continue(metadata_result, fn %{attrs: attrs} = context ->
          with :ok <- Eirinchan.Polls.check_creation(attrs, request, config, repo),
               :ok <- Antispam.check_post(board, attrs, request, config, repo: repo) do
            {:ok, context}
          end
        end)

      {reply_limit_us, reply_limit_result} =
        timed_continue(antispam_result, fn %{thread: thread} = context ->
          case PostsValidation.validate_reply_limit(board, thread, config, repo) do
            :ok -> {:ok, context}
            error -> error
          end
        end)

      {attempt_accounting_us, attempt_accounting_result} =
        timed_continue(reply_limit_result, fn context ->
          if upload_attempt? do
            case Antispam.reserve_upload_attempt(board, context.attrs, request, config,
                   repo: repo
                 ) do
              :ok -> {:ok, context}
              {:error, reason} -> {:error, reason}
            end
          else
            {:ok, context}
          end
        end)

      {prepare_us, prepare_result} =
        timed_continue(attempt_accounting_result, fn %{attrs: attrs, thread: thread} ->
          case upload_preparer.prepare_uploads(attrs, config, op?: op?) do
            {:ok, prepared_attrs} -> {:ok, %{attrs: prepared_attrs, thread: thread}}
            error -> error
          end
        end)

      {media_validation_us, media_validation_result} =
        timed_continue(prepare_result, fn %{attrs: attrs} = context ->
          with :ok <- PostsValidation.validate_upload(op?, attrs, config, request),
               :ok <- PostsValidation.validate_image_dimensions(attrs, config),
               :ok <-
                 PostsRequestGuards.validate_ipaccess_upload(attrs, request, config, board) do
            {:ok, context}
          end
        end)

      {image_limit_us, image_limit_result} =
        timed_continue(media_validation_result, fn %{attrs: attrs, thread: thread} = context ->
          case PostsValidation.validate_image_limit(board, thread, attrs, config, repo) do
            :ok -> {:ok, context}
            error -> error
          end
        end)

      {duplicate_upload_us, validation_result} =
        timed_continue(image_limit_result, fn %{attrs: attrs, thread: thread} = context ->
          case PostsValidation.validate_duplicate_upload(board, thread, attrs, config, repo) do
            :ok -> {:ok, context}
            error -> error
          end
        end)

      stages = [
        {"request_guards", request_guards_result},
        {"thread_lookup", thread_result},
        {"thread_lock", thread_guard_result},
        {"validation_base", validation_base_result},
        {"abuse_guards", abuse_guards_result},
        {"dnsbl", dnsbl_result},
        {"upload_preflight", upload_preflight_result},
        {"metadata", metadata_result},
        {"antispam", antispam_result},
        {"reply_limit", reply_limit_result},
        {"attempt_accounting", attempt_accounting_result},
        {"upload_prepare", prepare_result},
        {"media_validation", media_validation_result},
        {"image_limit", image_limit_result},
        {"duplicate_upload", validation_result}
      ]

      timings = %{
        prepare_us: prepare_us,
        request_guards_us: request_guards_us + thread_guard_us + abuse_guards_us,
        metadata_us: metadata_us,
        antispam_us: antispam_us + attempt_accounting_us,
        validation_base_us: validation_base_us + upload_preflight_us + media_validation_us,
        validation_queries_us:
          dnsbl_us + thread_lookup_us + reply_limit_us + image_limit_us + duplicate_upload_us,
        dnsbl_us: dnsbl_us,
        thread_lookup_us: thread_lookup_us,
        reply_limit_us: reply_limit_us,
        image_limit_us: image_limit_us,
        duplicate_upload_us: duplicate_upload_us,
        persistence_us: nil,
        pruning_us: 0,
        build_dispatch_us: 0
      }

      result =
        case validation_result do
          {:ok, %{attrs: attrs, thread: thread}} ->
            {persistence_us, persistence_result} =
              timed(fn ->
                PostsPersistence.create_post_record(
                  board,
                  thread,
                  attrs,
                  request,
                  repo,
                  config,
                  now,
                  upload_attempt?,
                  fn ->
                    maybe_bump_thread(thread, attrs, config, repo, now)
                    maybe_cycle_thread(board, thread, config, repo)
                    :ok
                  end
                )
              end)

            case persistence_result do
              {:ok, post} ->
                {pruning_us, _} = timed(fn -> maybe_prune_threads(board, post, config, repo) end)

                {build_dispatch_us, _} =
                  timed(fn ->
                    Build.rebuild_after_post(board, post, config: config, repo: repo)
                  end)

                success = {:ok, post, %{noko: false}}

                maybe_log_slow_post(
                  board,
                  attrs,
                  total_started_at,
                  %{
                    timings
                    | persistence_us: persistence_us,
                      pruning_us: pruning_us,
                      build_dispatch_us: build_dispatch_us
                  },
                  success,
                  config,
                  validation_failure_stage(stages)
                )

                success

              {:error, reason} ->
                maybe_log_slow_post(
                  board,
                  attrs,
                  total_started_at,
                  %{timings | persistence_us: persistence_us},
                  {:error, reason},
                  config,
                  "persistence"
                )

                {:error, reason}
            end

          {:error, reason} ->
            maybe_log_slow_post(
              board,
              attrs,
              total_started_at,
              timings,
              {:error, reason},
              config,
              validation_failure_stage(stages)
            )

            {:error, reason}
        end

      case prepare_result do
        {:ok, %{attrs: prepared_attrs}} -> upload_preparer.cleanup_uploads(prepared_attrs)
        _ -> :ok
      end

      result
    end
  end

  @spec update_thread_state(BoardRecord.t(), String.t() | integer(), map(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def update_thread_state(%BoardRecord{} = board, thread_id, attrs, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())

    with {:ok, [thread | _]} <- PostsThreadLookup.get_thread(board, thread_id, repo: repo),
         {:ok, updated_thread} <-
           thread
           |> Post.thread_state_changeset(attrs)
           |> repo.update() do
      _ = Build.rebuild_thread_state(board, updated_thread.id, config: config, repo: repo)
      {:ok, updated_thread}
    else
      {:error, :not_found} -> {:error, :not_found}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, changeset}
    end
  end

  @spec delete_post(BoardRecord.t(), String.t() | integer(), String.t() | nil, keyword()) ::
          {:ok, map()}
          | {:error, :post_not_found | :invalid_password | :post_too_old | Ecto.Changeset.t()}
  def delete_post(%BoardRecord{} = board, post_id, password, opts \\ []) do
    Eirinchan.MediaMutation.with_post(
      board,
      post_id,
      Keyword.get(opts, :repo, Repo),
      fn ->
        do_delete_post(board, post_id, password, opts)
      end,
      :post_not_found
    )
  end

  defp do_delete_post(board, post_id, password, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())
    password = trim_to_nil(password)

    with {:ok, normalized_post_id} <- PostsThreadLookup.normalize_thread_id(post_id),
         %Post{} = post <- get_post_record(repo, board, normalized_post_id),
         :ok <- validate_delete_password(post, password),
         :ok <- validate_public_delete_age(post, config),
         file_paths <- post_delete_file_paths(post, repo),
         {:ok, _deleted_post} <- repo.delete(post) do
      _ = maybe_recalculate_thread_bump_after_delete(post, config, repo)
      _ = sync_thread_metrics(board, post.thread_id, repo: repo)
      Enum.each(file_paths, &Uploads.remove/1)

      result =
        if is_nil(post.thread_id) do
          _ = Build.rebuild_after_delete(board, {:thread, post}, config: config, repo: repo)

          %{
            deleted_post_id: PublicIds.public_id(post),
            thread_id: PublicIds.public_id(post),
            thread_deleted: true
          }
        else
          _ =
            Build.rebuild_after_delete(board, {:reply, post.thread_id},
              config: config,
              repo: repo
            )

          %{
            deleted_post_id: PublicIds.public_id(post),
            thread_id: public_thread_id(repo, post),
            thread_deleted: false
          }
        end

      {:ok, result}
    else
      :error -> {:error, :post_not_found}
      nil -> {:error, :post_not_found}
      {:error, :invalid_password} -> {:error, :invalid_password}
      {:error, :post_too_old} -> {:error, :post_too_old}
      {:error, %Ecto.Changeset{} = changeset} -> {:error, changeset}
    end
  end

  defp validate_public_delete_age(%Post{inserted_at: inserted_at}, config) do
    max_age_minutes = Map.get(config, :delete_post_max_age_minutes, 3)

    if is_integer(max_age_minutes) and max_age_minutes > 0 and
         DateTime.diff(DateTime.utc_now(), inserted_at, :second) > max_age_minutes * 60 do
      {:error, :post_too_old}
    else
      :ok
    end
  end

  @spec get_post(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found}
  def get_post(%BoardRecord{} = board, post_id, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    with {:ok, normalized_post_id} <- PostsThreadLookup.normalize_thread_id(post_id),
         %Post{} = post <- get_post_record(repo, board, normalized_post_id) do
      {:ok, repo.preload(post, :extra_files)}
    else
      _ -> {:error, :not_found}
    end
  end

  @spec public_posts_map(BoardRecord.t(), [String.t() | integer()], keyword()) :: %{
          integer() => Post.t()
        }
  def public_posts_map(%BoardRecord{} = board, post_ids, opts \\ []) when is_list(post_ids) do
    repo = Keyword.get(opts, :repo, Repo)

    normalized_ids =
      post_ids
      |> Enum.map(&normalize_public_post_id/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    if normalized_ids == [] do
      %{}
    else
      from(post in Post,
        where: post.board_id == ^board.id and post.public_id in ^normalized_ids,
        preload: [:thread]
      )
      |> repo.all()
      |> Map.new(fn post -> {PublicIds.public_id(post), post} end)
    end
  end

  def tail_reply_public_ids_map(%BoardRecord{} = board, thread_ids, count, opts \\ [])
      when is_list(thread_ids) do
    repo = Keyword.get(opts, :repo, Repo)

    normalized_thread_ids =
      thread_ids
      |> Enum.filter(&is_integer/1)
      |> Enum.uniq()

    cond do
      normalized_thread_ids == [] ->
        %{}

      not is_integer(count) or count <= 0 ->
        %{}

      true ->
        tail =
          from post in Post,
            where:
              post.board_id == ^board.id and post.thread_id == parent_as(:target_thread).thread_id,
            order_by: [desc: post.inserted_at, desc: post.id],
            limit: ^count,
            select: %{thread_id: post.thread_id, public_id: post.public_id}

        from(
          thread in fragment(
            "SELECT unnest(?) AS thread_id",
            type(^normalized_thread_ids, {:array, :id})
          ),
          as: :target_thread,
          inner_lateral_join: reply in subquery(tail),
          on: true,
          select: {reply.thread_id, reply.public_id}
        )
        |> repo.all()
        |> Enum.reduce(%{}, fn {thread_id, public_id}, acc ->
          Map.update(acc, thread_id, MapSet.new([public_id]), &MapSet.put(&1, public_id))
        end)
    end
  end

  @spec get_post_by_internal_id(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found}
  def get_post_by_internal_id(%BoardRecord{} = board, post_id, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    with {:ok, normalized_post_id} <- PostsThreadLookup.normalize_internal_thread_id(post_id),
         %Post{} = post <- repo.get_by(Post, id: normalized_post_id, board_id: board.id) do
      {:ok, repo.preload(post, :extra_files)}
    else
      _ -> {:error, :not_found}
    end
  end

  def captcha_required?(config, op?) do
    PostsRequestGuards.captcha_required?(config, op?)
  end

  @max_public_post_id 2_147_483_647

  defp normalize_public_post_id(value)
       when is_integer(value) and value > 0 and value <= @max_public_post_id,
       do: value

  defp normalize_public_post_id(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {parsed, ""} when parsed > 0 and parsed <= @max_public_post_id -> parsed
      _ -> nil
    end
  end

  defp normalize_public_post_id(_value), do: nil

  def recalculate_thread_bump(board, thread_id, opts \\ []) do
    if is_nil(thread_id) do
      :ok
    else
      repo = Keyword.get(opts, :repo, Repo)
      config = Keyword.get(opts, :config, Config.compose())

      with %Post{} = thread <-
             repo.one(
               from post in Post,
                 where:
                   post.id == ^thread_id and post.board_id == ^board.id and is_nil(post.thread_id)
             ) do
        if config.anti_bump_flood and not thread.sage do
          bump_at =
            from(post in Post,
              where:
                post.id == ^thread.id or
                  (post.thread_id == ^thread.id and
                     fragment(
                       "COALESCE(lower(trim(?)), '') NOT IN ('sage', 'polite sage')",
                       post.email
                     )),
              select: max(post.inserted_at)
            )
            |> repo.one()

          repo.update_all(
            from(post in Post, where: post.id == ^thread.id),
            set: [bump_at: bump_at || thread.inserted_at]
          )
        else
          {0, nil}
        end

        :ok
      else
        _ -> :ok
      end
    end
  end

  @spec sync_thread_metrics(BoardRecord.t(), String.t() | integer() | nil, keyword()) ::
          :ok | {:error, term()}
  def sync_thread_metrics(board, thread_id, opts \\ [])
  def sync_thread_metrics(_board, nil, _opts), do: :ok

  def sync_thread_metrics(%BoardRecord{} = board, thread_id, opts) do
    repo = Keyword.get(opts, :repo, Repo)

    with {:ok, %Post{} = thread} <-
           PostsThreadLookup.fetch_thread_by_internal_id(board, thread_id, repo) do
      metrics = thread_metrics(repo, board.id, thread.id)

      thread
      |> Ecto.Changeset.change(
        cached_reply_count: metrics.reply_count,
        cached_image_count: metrics.image_count,
        cached_last_reply_at: metrics.last_reply_at,
        updated_at: DateTime.utc_now() |> DateTime.truncate(:second)
      )
      |> repo.update()
      |> case do
        {:ok, _thread} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      _ -> :ok
    end
  end

  defp maybe_prune_threads(_board, %Post{thread_id: thread_id}, _config, _repo)
       when not is_nil(thread_id),
       do: :ok

  defp maybe_prune_threads(board, %Post{} = new_post, config, repo) do
    archive_policy = archive_pruning_policy(board, config, repo)

    PostsPruning.prune_after_post(board, new_post, config, repo, fn thread_id, reason ->
      case get_post_by_internal_id(board, thread_id, repo: repo) do
        {:ok, thread} ->
          prune_thread(board, thread, new_post, reason, archive_policy, config, repo)

        _ ->
          :ok
      end
    end)
  end

  defp prune_thread(board, thread, new_post, reason, archive_policy, config, repo) do
    reply_count = prune_reply_count(reason)

    if archive_eligible?(archive_policy, reply_count) do
      {:archive, target_board, _min_replies, target_config} = archive_policy

      case move_thread(
             board,
             PublicIds.public_id(thread),
             target_board,
             repo: repo,
             source_config: config,
             target_config: target_config
           ) do
        {:ok, _moved_thread} ->
          maybe_log_automatic_prune(board, thread, new_post, reason, :move)

        {:error, move_error} ->
          log_archive_move_failure(board, target_board, thread, move_error)
      end
    else
      case moderate_delete_post(board, PublicIds.public_id(thread), repo: repo, config: config) do
        {:ok, _result} -> maybe_log_automatic_prune(board, thread, new_post, reason, :delete)
        _error -> :ok
      end
    end
  end

  defp archive_pruning_policy(board, config, repo) do
    min_replies = Map.get(config, :archive_min_replies, 0)

    with target_uri when is_binary(target_uri) <-
           archive_board_uri(Map.get(config, :archive_board)),
         %BoardRecord{} = target_board <- Boards.get_board_by_uri(target_uri, repo: repo),
         false <- target_board.id == board.id do
      {:archive, target_board, min_replies, archive_board_config(target_board)}
    else
      _ -> :delete
    end
  end

  defp archive_board_uri(value) when is_binary(value) do
    value = value |> String.trim() |> String.trim("/")

    if value == "" or String.downcase(value) == "none", do: nil, else: value
  end

  defp archive_board_uri(_value), do: nil

  defp archive_board_config(board) do
    instance_config = Settings.current_instance_config()
    base_config = Config.compose(nil, instance_config, %{})

    runtime_board =
      board
      |> BoardRecord.to_board()
      |> Board.with_runtime_paths(base_config)

    Config.compose(nil, instance_config, board.config_overrides || %{}, board: runtime_board)
  end

  defp archive_eligible?({:archive, _target_board, min_replies, _target_config}, reply_count)
       when is_integer(reply_count) and is_integer(min_replies),
       do: min_replies == 0 or reply_count > min_replies

  defp archive_eligible?(_policy, _reply_count), do: false

  defp prune_reply_count({:overflow, reply_count}), do: reply_count
  defp prune_reply_count({:early_404, reply_count}), do: reply_count
  defp prune_reply_count({:early_404_gap, _score, reply_count}), do: reply_count
  defp prune_reply_count(_reason), do: 0

  defp maybe_log_automatic_prune(_board, _thread, _new_post, {:early_404, reply_count}, _action)
       when not is_integer(reply_count),
       do: :ok

  defp maybe_log_automatic_prune(board, thread, new_post, {:early_404, reply_count}, action) do
    if not is_nil(new_post.thread_id) do
      :ok
    else
      ModerationLog.log_action(%{
        board_uri: board.uri,
        text:
          "Automatically #{prune_action_verb(action)} thread ##{PublicIds.public_id(thread)} due to new thread ##{PublicIds.public_id(new_post)} (early 404 is set, ##{PublicIds.public_id(thread)} had #{reply_count} replies)"
      })
    end
  end

  defp maybe_log_automatic_prune(
         board,
         thread,
         new_post,
         {:early_404_gap, score, _reply_count},
         action
       )
       when is_integer(score) do
    if not is_nil(new_post.thread_id) do
      :ok
    else
      ModerationLog.log_action(%{
        board_uri: board.uri,
        text:
          "Automatically #{prune_action_verb(action)} thread ##{PublicIds.public_id(thread)} due to new thread ##{PublicIds.public_id(new_post)} (gap pruning is set, ##{PublicIds.public_id(thread)} scored #{score})"
      })
    end
  end

  defp maybe_log_automatic_prune(_board, _thread, _new_post, _reason, _action), do: :ok

  defp prune_action_verb(:move), do: "moving"
  defp prune_action_verb(:delete), do: "deleting"

  defp log_archive_move_failure(board, target_board, thread, reason) do
    LogSystem.log(
      :error,
      "posts.pruning.archive_move_failed",
      "posts.pruning.archive_move_failed",
      %{
        board: board.uri,
        target_board: target_board.uri,
        thread_id: PublicIds.public_id(thread),
        reason: archive_move_failure_reason(reason)
      }
    )
  end

  defp archive_move_failure_reason(%Ecto.Changeset{}), do: "changeset"
  defp archive_move_failure_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp archive_move_failure_reason(_reason), do: "unknown"

  @spec update_post(BoardRecord.t(), String.t() | integer(), map(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t() | :cite_insert_failed}
  def update_post(%BoardRecord{} = board, post_id, attrs, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())
    attrs = normalize_attrs(attrs)

    with {:ok, post} <- get_post(board, post_id, repo: repo),
         {:ok, attrs} <- normalize_moderation_post_update(post, attrs, config),
         :ok <- Eirinchan.Polls.validate_edit(post, attrs) do
      case repo.transaction(fn ->
             with {:ok, updated_post} <-
                    post
                    |> Post.create_changeset(attrs)
                    |> repo.update(),
                  :ok <- replace_citations(board, updated_post, repo) do
               repo.preload(updated_post, :extra_files)
             else
               {:error, reason} -> repo.rollback(reason)
             end
           end) do
        {:ok, updated_post} ->
          _ = Build.rebuild_after_post_update(board, updated_post, config: config, repo: repo)
          {:ok, updated_post}

        {:error, :not_found} ->
          {:error, :not_found}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  @spec moderate_delete_post(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, map()} | {:error, :post_not_found | Ecto.Changeset.t()}
  def moderate_delete_post(%BoardRecord{} = board, post_id, opts \\ []) do
    PostsModeration.moderate_delete_post(board, post_id, opts)
  end

  @spec moderate_delete_posts_by_ip(BoardRecord.t() | [BoardRecord.t()], String.t(), keyword()) ::
          {:ok, map()} | {:error, term()}
  def moderate_delete_posts_by_ip(board_or_boards, ip_subnet, opts \\ [])

  def moderate_delete_posts_by_ip(%BoardRecord{} = board, ip_subnet, opts) do
    moderate_delete_posts_by_ip([board], ip_subnet, opts)
  end

  def moderate_delete_posts_by_ip(boards, ip_subnet, opts) when is_list(boards) do
    PostsModeration.moderate_delete_posts_by_ip(boards, ip_subnet, opts)
  end

  def ban_subnet_and_delete_files(%BoardRecord{} = board, post_id, moderator, opts \\ []) do
    PostsModeration.ban_subnet_and_delete_files(board, post_id, moderator, opts)
  end

  def null_all_post_ips(opts \\ []) do
    PostsModeration.null_all_post_ips(opts)
  end

  @spec delete_post_files(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def delete_post_files(%BoardRecord{} = board, post_id, opts \\ []) do
    PostsModeration.delete_post_files(board, post_id, opts)
  end

  @spec public_delete_post_files(
          BoardRecord.t(),
          String.t() | integer(),
          String.t() | nil,
          keyword()
        ) ::
          {:ok, Post.t()} | {:error, :not_found | :invalid_password | Ecto.Changeset.t()}
  def public_delete_post_files(%BoardRecord{} = board, post_id, password, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    password = trim_to_nil(password)

    with {:ok, post} <- get_post(board, post_id, repo: repo),
         :ok <- validate_delete_password(post, password) do
      PostsModeration.delete_post_files(board, post_id, opts)
    end
  end

  @spec delete_post_file(BoardRecord.t(), String.t() | integer(), non_neg_integer(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def delete_post_file(%BoardRecord{} = board, post_id, file_index, opts \\ []) do
    PostsModeration.delete_post_file(board, post_id, file_index, opts)
  end

  @spec spoilerize_post_files(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def spoilerize_post_files(%BoardRecord{} = board, post_id, opts \\ []) do
    PostsModeration.spoilerize_post_files(board, post_id, opts)
  end

  @spec spoilerize_post_file(
          BoardRecord.t(),
          String.t() | integer(),
          non_neg_integer(),
          keyword()
        ) ::
          {:ok, Post.t()} | {:error, :not_found | Ecto.Changeset.t()}
  def spoilerize_post_file(%BoardRecord{} = board, post_id, file_index, opts \\ []) do
    PostsModeration.spoilerize_post_file(board, post_id, file_index, opts)
  end

  @spec move_thread(
          BoardRecord.t(),
          String.t() | integer(),
          BoardRecord.t(),
          keyword()
        ) :: {:ok, Post.t()} | {:error, :not_found | :upload_failed | Ecto.Changeset.t()}
  def move_thread(
        %BoardRecord{} = source_board,
        thread_id,
        %BoardRecord{} = target_board,
        opts \\ []
      ) do
    PostsModeration.move_thread(source_board, thread_id, target_board, opts)
  end

  @spec move_reply(
          BoardRecord.t(),
          String.t() | integer(),
          BoardRecord.t(),
          String.t() | integer(),
          keyword()
        ) :: {:ok, Post.t()} | {:error, :not_found | :upload_failed | Ecto.Changeset.t()}
  def move_reply(
        %BoardRecord{} = source_board,
        post_id,
        %BoardRecord{} = target_board,
        target_thread_id,
        opts \\ []
      ) do
    PostsModeration.move_reply(source_board, post_id, target_board, target_thread_id, opts)
  end

  @spec list_threads(BoardRecord.t(), keyword()) :: [Post.t()]
  def list_threads(%BoardRecord{} = board, opts \\ []) do
    config = Keyword.get(opts, :config, Config.compose())
    page = Keyword.get(opts, :page, 1)
    {:ok, page_data} = list_threads_page(board, page, Keyword.put(opts, :config, config))
    Enum.map(page_data.threads, & &1.thread)
  end

  @spec get_thread_by_internal_id(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, [Post.t()]} | {:error, :not_found}
  def get_thread_by_internal_id(%BoardRecord{} = board, thread_id, opts \\ []) do
    PostsThreadLookup.get_thread_by_internal_id(board, thread_id, opts)
  end

  @spec get_thread_view_by_internal_id(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, map()} | {:error, :not_found}
  def get_thread_view_by_internal_id(%BoardRecord{} = board, thread_id, opts \\ []) do
    PostsThreadLookup.get_thread_view_by_internal_id(board, thread_id, opts)
  end

  @spec list_recent_posts(keyword()) :: [Post.t()]
  def list_recent_posts(opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = Keyword.get(opts, :limit, 25)
    board_ids = Keyword.get(opts, :board_ids)
    search_query = Keyword.get(opts, :query)
    ip_subnet = Keyword.get(opts, :ip_subnet)
    inserted_before = Keyword.get(opts, :inserted_before)

    query =
      from post in Post,
        order_by: [desc: post.inserted_at, desc: post.id],
        limit: ^limit

    query =
      case board_ids do
        ids when is_list(ids) -> from post in query, where: post.board_id in ^ids
        _ -> query
      end

    query =
      case inserted_before do
        %NaiveDateTime{} = cutoff -> from post in query, where: post.inserted_at < ^cutoff
        _ -> query
      end

    query =
      case trim_to_nil(search_query) do
        nil ->
          query

        term ->
          apply_search_filter(query, term)
      end

    query =
      case trim_to_nil(ip_subnet) do
        nil -> query
        normalized_ip -> from post in query, where: post.ip_subnet == ^normalized_ip
      end

    query
    |> repo.all()
    |> repo.preload([:board, :thread])
  end

  @spec search_posts(BoardRecord.t(), String.t(), keyword()) ::
          {:ok, [Post.t()]} | {:query_too_broad | :query_too_complex, [Post.t()]}
  def search_posts(%BoardRecord{} = board, phrase, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    limit = Keyword.get(opts, :limit, 100)
    max_terms = Config.positive_integer(Keyword.get(opts, :max_terms), 12)
    {query_text, filters} = extract_search_query_parts(phrase)

    cond do
      search_query_too_broad?(query_text, filters) ->
        {:query_too_broad, []}

      search_term_count(query_text, filters) > max_terms ->
        {:query_too_complex, []}

      true ->
        posts =
          from(post in Post,
            where: post.board_id == ^board.id,
            order_by: [desc: post.inserted_at, desc: post.id],
            limit: ^limit
          )
          |> apply_search_text(query_text)
          |> apply_search_filters(filters)
          |> repo.all()
          |> repo.preload([:board, :thread])

        if length(posts) == limit do
          {:query_too_broad, posts}
        else
          {:ok, posts}
        end
    end
  end

  @spec list_cites_for_post(Post.t() | integer(), keyword()) :: [Cite.t()]
  def list_cites_for_post(%Post{id: post_id}, opts), do: list_cites_for_post(post_id, opts)

  def list_cites_for_post(post_id, opts) do
    repo = Keyword.get(opts, :repo, Repo)

    repo.all(
      from cite in Cite, where: cite.post_id == ^post_id, order_by: [asc: cite.target_post_id]
    )
  end

  @spec backlinks_map_for_posts([Post.t() | integer()], keyword()) :: %{integer() => [integer()]}
  def backlinks_map_for_posts(posts_or_ids, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    post_ids =
      posts_or_ids
      |> Enum.map(fn
        %Post{id: id} -> id
        id when is_integer(id) -> id
      end)
      |> Enum.uniq()

    if post_ids == [] do
      %{}
    else
      visible_posts =
        case Enum.all?(posts_or_ids, &match?(%Post{}, &1)) do
          true ->
            posts_or_ids

          false ->
            repo.all(
              from post in Post,
                where: post.id in ^post_ids,
                select: %{id: post.id, public_id: post.public_id}
            )
        end

      public_ids_by_internal =
        Map.new(visible_posts, fn post -> {post.id, PublicIds.public_id(post)} end)

      rows =
        repo.all(
          from cite in Cite,
            where: cite.target_post_id in ^post_ids,
            order_by: [asc: cite.post_id],
            select: {cite.target_post_id, cite.post_id}
        )

      Enum.reduce(rows, %{}, fn {target_post_id, post_id}, acc ->
        case {Map.get(public_ids_by_internal, target_post_id),
              Map.get(public_ids_by_internal, post_id)} do
          {target_public_id, post_public_id}
          when is_integer(target_public_id) and is_integer(post_public_id) ->
            Map.update(acc, target_public_id, [post_public_id], fn ids ->
              if post_public_id in ids, do: ids, else: ids ++ [post_public_id]
            end)

          _ ->
            acc
        end
      end)
    end
  end

  defp public_thread_id(repo, %Post{thread_id: thread_id}) when is_integer(thread_id) do
    case repo.get(Post, thread_id) do
      %Post{} = thread -> PublicIds.public_id(thread)
      _ -> thread_id
    end
  end

  defp get_post_record(repo, board, normalized_post_id) do
    repo.get_by(Post, public_id: normalized_post_id, board_id: board.id) ||
      repo.get_by(Post, id: normalized_post_id, board_id: board.id)
  end

  @spec list_nntp_references_for_post(Post.t() | integer(), keyword()) :: [NntpReference.t()]
  def list_nntp_references_for_post(%Post{id: post_id}, opts),
    do: list_nntp_references_for_post(post_id, opts)

  def list_nntp_references_for_post(post_id, opts) do
    repo = Keyword.get(opts, :repo, Repo)

    repo.all(
      from reference in NntpReference,
        where: reference.post_id == ^post_id,
        order_by: [asc: reference.target_post_id]
    )
  end

  @spec list_page_data(BoardRecord.t(), keyword()) :: {:ok, [map()]}
  def list_page_data(%BoardRecord{} = board, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get_lazy(opts, :config, &Config.compose/0)
    {threads_per_page, max_pages} = index_page_limits(config)
    limit = threads_per_page * max_pages

    thread_pages =
      from(thread in index_threads_query(board), limit: ^limit)
      |> repo.all()
      |> repo.preload(:extra_files)
      |> build_thread_summaries(board, config, repo, include_replies: true)
      |> chunk_index_threads(threads_per_page)

    total_pages = length(thread_pages)
    pages = build_pages(board, total_pages, config)

    {:ok,
     thread_pages
     |> Enum.with_index(1)
     |> Enum.map(fn {summaries, page} ->
       index_page_data(board, summaries, page, total_pages, pages)
     end)}
  end

  @spec list_thread_activity_pages(BoardRecord.t(), keyword()) :: [map()]
  def list_thread_activity_pages(%BoardRecord{} = board, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get_lazy(opts, :config, &Config.compose/0)
    {threads_per_page, max_pages} = index_page_limits(config)
    limit = threads_per_page * max_pages

    from(thread in index_threads_query(board),
      limit: ^limit,
      select: map(thread, [:id, :public_id, :cached_last_reply_at, :bump_at, :inserted_at])
    )
    |> repo.all()
    |> chunk_index_threads(threads_per_page)
    |> Enum.map(fn threads ->
      %{
        threads:
          Enum.map(threads, fn thread ->
            %{
              thread: thread,
              last_modified:
                latest_activity_at(
                  thread.cached_last_reply_at,
                  thread.bump_at,
                  thread.inserted_at
                )
            }
          end)
      }
    end)
  end

  defp chunk_index_threads([], _threads_per_page), do: [[]]

  defp chunk_index_threads(threads, threads_per_page),
    do: Enum.chunk_every(threads, threads_per_page)

  @spec list_overboard_threads([BoardRecord.t()], keyword()) :: [
          %{board: BoardRecord.t(), config: map(), summary: map()}
        ]
  def list_overboard_threads(boards, opts \\ []) when is_list(boards) do
    case list_overboard_page(boards, 1, opts) do
      {:ok, page} -> page.threads
      {:error, :not_found} -> []
    end
  end

  @spec list_overboard_page([BoardRecord.t()], pos_integer(), keyword()) ::
          {:ok,
           %{
             threads: [map()],
             page: pos_integer(),
             total_pages: pos_integer(),
             total_threads: non_neg_integer()
           }}
          | {:error, :not_found}
  def list_overboard_page(boards, page, opts \\ []) when is_list(boards) and is_integer(page) do
    repo = Keyword.get(opts, :repo, Repo)
    config_by_board = Keyword.get(opts, :config_by_board, %{})
    excluded = Keyword.get(opts, :exclude, []) |> MapSet.new()
    thread_limit = max(Keyword.get(opts, :thread_limit, 15), 0)

    boards =
      boards
      |> Enum.reject(&MapSet.member?(excluded, &1.uri))

    board_map = Map.new(boards, &{&1.id, &1})
    board_ids = Map.keys(board_map)

    if board_ids == [] or thread_limit == 0 do
      {:ok, %{threads: [], page: 1, total_pages: 1, total_threads: 0}}
    else
      activity_query =
        from thread in Post,
          left_join: reply in Post,
          on: reply.thread_id == thread.id and reply.board_id == thread.board_id,
          where: thread.board_id in ^board_ids and is_nil(thread.thread_id),
          group_by: thread.id,
          select: %{
            id: thread.id,
            activity_at:
              fragment(
                "GREATEST(COALESCE(MAX(?), ?), COALESCE(?, ?))",
                reply.inserted_at,
                thread.inserted_at,
                thread.bump_at,
                thread.inserted_at
              )
          }

      total_threads =
        repo.one(from activity in subquery(activity_query), select: count(activity.id)) || 0

      total_pages =
        case total_threads do
          0 -> 1
          count -> div(count + thread_limit - 1, thread_limit)
        end

      if page < 1 or page > total_pages do
        {:error, :not_found}
      else
        offset = (page - 1) * thread_limit

        threads =
          repo.all(
            from post in Post,
              join: activity in subquery(activity_query),
              on: activity.id == post.id,
              order_by: [desc: activity.activity_at, desc: post.inserted_at, desc: post.id],
              limit: ^thread_limit,
              offset: ^offset
          )
          |> repo.preload([:board, :extra_files])

        summaries_by_thread_id =
          threads
          |> Enum.group_by(& &1.board_id)
          |> Enum.flat_map(fn {board_id, board_threads} ->
            board = Map.fetch!(board_map, board_id)
            config = Map.fetch!(config_by_board, board_id)

            build_thread_summaries(board_threads, board, config, repo, include_replies: true)
            |> Enum.map(&{&1.thread.id, &1})
          end)
          |> Map.new()

        {:ok,
         %{
           threads:
             Enum.map(threads, fn thread ->
               board = Map.fetch!(board_map, thread.board_id)

               %{
                 board: board,
                 config: Map.fetch!(config_by_board, board.id),
                 summary: Map.fetch!(summaries_by_thread_id, thread.id)
               }
             end),
           page: page,
           total_pages: total_pages,
           total_threads: total_threads
         }}
      end
    end
  end

  @spec list_catalog_page(BoardRecord.t(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, :not_found}
  def list_catalog_page(%BoardRecord{} = board, page, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get(opts, :config, Config.compose())
    sort_by = normalize_catalog_sort(Keyword.get(opts, :sort_by, "bump:desc"))
    search_term = normalize_catalog_search(Keyword.get(opts, :search, ""))

    base_query =
      from post in Post,
        where: post.board_id == ^board.id and is_nil(post.thread_id)

    base_query =
      if search_term == "" do
        base_query
      else
        pattern = "%" <> search_term <> "%"

        from post in base_query,
          where:
            ilike(fragment("COALESCE(?, '')", post.subject), ^pattern) or
              ilike(fragment("COALESCE(?, '')", post.body), ^pattern)
      end

    total_threads = repo.aggregate(base_query, :count, :id)

    page_size =
      if config.catalog_pagination do
        Pagination.page_size(config.catalog_threads_per_page, 100)
      else
        max(total_threads, 1)
      end

    total_pages = Pagination.page_count(total_threads, page_size)

    if page < 1 or page > total_pages do
      {:error, :not_found}
    else
      offset = (page - 1) * page_size

      thread_query =
        base_query
        |> order_catalog_threads(sort_by)
        |> then(fn query -> from q in query, limit: ^page_size, offset: ^offset end)

      threads =
        repo.all(thread_query)
        |> repo.preload(:extra_files)

      summaries = build_thread_summaries(threads, board, config, repo, include_replies: false)

      {:ok,
       %{
         board: board,
         threads: summaries,
         page: page,
         total_pages: total_pages,
         pages: build_catalog_pages(board, total_pages, config)
       }}
    end
  end

  defp order_catalog_threads(query, "time:desc") do
    from post in query,
      order_by: [desc: post.sticky, desc: post.inserted_at, desc: post.id]
  end

  defp order_catalog_threads(query, "reply:desc") do
    from post in query,
      order_by: [
        desc: post.sticky,
        desc: post.cached_reply_count,
        desc_nulls_last: post.bump_at,
        desc: post.inserted_at,
        desc: post.id
      ]
  end

  defp order_catalog_threads(query, _sort_by) do
    from post in query,
      order_by: [
        desc: post.sticky,
        desc_nulls_last: post.bump_at,
        desc: post.inserted_at,
        desc: post.id
      ]
  end

  defp normalize_catalog_sort(value) when value in ["bump:desc", "time:desc", "reply:desc"],
    do: value

  defp normalize_catalog_sort(_value), do: "bump:desc"

  defp normalize_catalog_search(value) when is_binary(value), do: String.trim(value)
  defp normalize_catalog_search(_value), do: ""

  @spec list_threads_page(BoardRecord.t(), pos_integer(), keyword()) ::
          {:ok, map()} | {:error, :not_found}
  def list_threads_page(%BoardRecord{} = board, page, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    config = Keyword.get_lazy(opts, :config, &Config.compose/0)
    {threads_per_page, max_pages} = index_page_limits(config)
    thread_query = index_threads_query(board)
    total_threads = repo.aggregate(thread_query, :count, :id)
    total_pages = Pagination.page_count(total_threads, threads_per_page, max_pages: max_pages)

    if page < 1 or page > total_pages do
      {:error, :not_found}
    else
      offset = (page - 1) * threads_per_page

      summaries =
        from(thread in thread_query, limit: ^threads_per_page, offset: ^offset)
        |> repo.all()
        |> repo.preload(:extra_files)
        |> build_thread_summaries(board, config, repo, include_replies: true)

      pages = build_pages(board, total_pages, config)
      {:ok, index_page_data(board, summaries, page, total_pages, pages)}
    end
  end

  defp index_threads_query(board) do
    from post in Post,
      where: post.board_id == ^board.id and is_nil(post.thread_id),
      order_by: [
        desc: post.sticky,
        desc_nulls_last: post.bump_at,
        desc: post.inserted_at,
        desc: post.id
      ]
  end

  defp index_page_limits(config) do
    {Pagination.page_size(config.threads_per_page, 10),
     Pagination.page_size(config.max_pages, 10)}
  end

  defp index_page_data(board, summaries, page, total_pages, pages) do
    %{board: board, threads: summaries, page: page, total_pages: total_pages, pages: pages}
  end

  @spec get_thread(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, [Post.t()]} | {:error, :not_found}
  def get_thread(%BoardRecord{} = board, thread_id, opts \\ []) do
    PostsThreadLookup.get_thread(board, thread_id, opts)
  end

  @spec find_thread_page(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, pos_integer()} | {:error, :not_found}
  def find_thread_page(%BoardRecord{} = board, thread_id, opts \\ []) do
    opts = Keyword.put_new(opts, :config, Config.compose())
    PostsThreadLookup.find_thread_page(board, thread_id, opts)
  end

  @spec get_thread_view(BoardRecord.t(), String.t() | integer(), keyword()) ::
          {:ok, map()} | {:error, :not_found}
  def get_thread_view(%BoardRecord{} = board, thread_id, opts \\ []) do
    opts = Keyword.put_new(opts, :config, Config.compose())
    PostsThreadLookup.get_thread_view(board, thread_id, opts)
  end

  @spec fetch_thread(BoardRecord.t(), String.t() | integer() | nil, keyword()) ::
          {:ok, Post.t() | nil} | {:error, :thread_not_found}
  def fetch_thread(%BoardRecord{} = board, thread_id, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)
    PostsThreadLookup.fetch_thread(board, thread_id, repo)
  end

  defp normalize_attrs(attrs) do
    attrs
    |> Enum.into(%{}, fn
      {key, value} when is_atom(key) -> {Atom.to_string(key), value}
      pair -> pair
    end)
    |> normalize_legacy_post_params()
  end

  defp normalize_legacy_post_params(attrs) do
    attrs
    |> put_alias("thread", Map.get(attrs, "resto") || Map.get(attrs, "thread_id"))
    |> put_alias("body", Map.get(attrs, "com") || Map.get(attrs, "message"))
    |> put_alias("subject", Map.get(attrs, "sub") || Map.get(attrs, "topic"))
    |> put_alias("password", Map.get(attrs, "pwd"))
    |> put_alias("g-recaptcha-response", Map.get(attrs, "recaptcha_response_field"))
    |> put_alias("h-captcha-response", Map.get(attrs, "hcaptcha_response"))
    |> maybe_infer_legacy_post_button()
  end

  defp maybe_infer_legacy_post_button(%{"post" => post} = attrs)
       when is_binary(post) and post != "",
       do: attrs

  defp maybe_infer_legacy_post_button(%{"mode" => mode} = attrs) do
    case String.downcase(String.trim(to_string(mode))) do
      "regist" ->
        if is_nil(blank_to_nil(Map.get(attrs, "thread"))) do
          Map.put(attrs, "post", "New Thread")
        else
          Map.put(attrs, "post", "Reply")
        end

      _ ->
        attrs
    end
  end

  defp maybe_infer_legacy_post_button(attrs), do: attrs

  defp put_alias(attrs, _key, nil), do: attrs

  defp put_alias(attrs, key, value) do
    case Map.get(attrs, key) do
      nil -> Map.put(attrs, key, value)
      "" -> Map.put(attrs, key, value)
      _ -> attrs
    end
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(value), do: value

  defp trim_to_nil(nil), do: nil

  defp trim_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_post_metadata(attrs, config, request, op?) do
    attrs =
      attrs
      |> PostsMetadata.normalize(config, request, op?)
      |> case do
        {:ok, metadata_attrs} -> metadata_attrs
      end
      |> normalize_post_text(config)

    with {:ok, attrs} <- PostsFlags.normalize(attrs, config, request) do
      Eirinchan.Polls.attach(attrs)
    end
  end

  @spec compat_body(Post.t()) :: String.t()
  def compat_body(%Post{} = post) do
    modifiers =
      []
      |> maybe_append_modifier("flag", join_modifier_values(post.flag_codes))
      |> maybe_append_modifier("flag alt", join_modifier_values(post.flag_alts))
      |> maybe_append_modifier("tag", post.tag)
      |> maybe_append_modifier("proxy", post.proxy)
      |> maybe_append_modifier("trip", post.tripcode)

    Enum.join([post.body || "" | modifiers], "")
  end

  defp maybe_append_modifier(modifiers, _name, nil), do: modifiers
  defp maybe_append_modifier(modifiers, _name, ""), do: modifiers

  defp maybe_append_modifier(modifiers, name, value) do
    modifiers ++ ["\n<tinyboard #{name}>#{value}</tinyboard>"]
  end

  defp join_modifier_values(values) when is_list(values), do: Enum.join(values, ",")
  defp join_modifier_values(_values), do: nil

  defp normalize_post_text(attrs, config) do
    attrs
    |> maybe_strip_combining_chars(config)
    |> EmojiShortcodes.replace_body(config)
    |> apply_wordfilters(config)
    |> escape_markup_modifiers()
  end

  defp maybe_strip_combining_chars(attrs, %{strip_combining_chars: true}) do
    Enum.reduce(["name", "email", "subject", "body"], attrs, fn field, acc ->
      Map.update(acc, field, nil, fn
        nil -> nil
        value -> String.replace(value, ~r/\p{M}+/u, "")
      end)
    end)
  end

  defp maybe_strip_combining_chars(attrs, _config), do: attrs

  defp apply_wordfilters(attrs, %{wordfilters: filters}) when is_list(filters) do
    Enum.reduce(filters, attrs, fn filter, acc ->
      case normalize_wordfilter(filter) do
        nil ->
          acc

        {:literal, pattern, replacement} ->
          Map.update(acc, "body", nil, fn
            nil ->
              nil

            value ->
              Regex.replace(Regex.compile!(Regex.escape(pattern), "iu"), value, replacement)
          end)

        {:regex, pattern, replacement} ->
          Map.update(acc, "body", nil, fn
            nil -> nil
            value -> Regex.replace(pattern, value, replacement)
          end)
      end
    end)
  end

  defp apply_wordfilters(attrs, _config), do: attrs

  defp normalize_wordfilter({pattern, replacement})
       when is_binary(pattern) and is_binary(replacement) do
    {:literal, pattern, replacement}
  end

  defp normalize_wordfilter({pattern, replacement, regex?})
       when is_binary(pattern) and is_binary(replacement) do
    if truthy?(regex?) do
      {:regex, Regex.compile!(pattern, "u"), replacement}
    else
      {:literal, pattern, replacement}
    end
  end

  defp normalize_wordfilter([pattern, replacement])
       when is_binary(pattern) and is_binary(replacement) do
    {:literal, pattern, replacement}
  end

  defp normalize_wordfilter([pattern, replacement, regex?])
       when is_binary(pattern) and is_binary(replacement) do
    if truthy?(regex?) do
      {:regex, Regex.compile!(pattern, "u"), replacement}
    else
      {:literal, pattern, replacement}
    end
  end

  defp normalize_wordfilter(%{"pattern" => pattern, "replacement" => replacement} = entry)
       when is_binary(pattern) and is_binary(replacement) do
    if truthy?(Map.get(entry, "regex")) do
      {:regex, Regex.compile!(pattern, "u"), replacement}
    else
      {:literal, pattern, replacement}
    end
  end

  defp normalize_wordfilter(%{pattern: pattern, replacement: replacement} = entry)
       when is_binary(pattern) and is_binary(replacement) do
    if truthy?(Map.get(entry, :regex)) do
      {:regex, Regex.compile!(pattern, "u"), replacement}
    else
      {:literal, pattern, replacement}
    end
  end

  defp normalize_wordfilter(_filter), do: nil

  defp truthy?(value) when value in [true, "true", "1", 1, "yes", "on"], do: true
  defp truthy?(_value), do: false

  defp escape_markup_modifiers(attrs) do
    Enum.reduce(["body"], attrs, fn field, acc ->
      Map.update(acc, field, nil, fn
        nil ->
          nil

        value ->
          value
          |> String.replace("<tinyboard", "&lt;tinyboard")
          |> String.replace("</tinyboard>", "&lt;/tinyboard&gt;")
      end)
    end)
  end

  def replace_citations(board, post, repo) do
    from(cite in Cite, where: cite.post_id == ^post.id) |> repo.delete_all()
    from(reference in NntpReference, where: reference.post_id == ^post.id) |> repo.delete_all()
    PostsPersistence.store_citations(board, post, repo)
  end

  defp maybe_bump_thread(nil, _attrs, _config, _repo, _now), do: :ok

  defp maybe_bump_thread(thread, attrs, config, repo, now) do
    should_bump =
      not PostsEmail.sage?(attrs["email"]) and not thread.sage and
        bump_allowed?(thread, config, repo)

    if config.anti_bump_flood and not thread.sage do
      bump_at =
        from(post in Post,
          where:
            post.id == ^thread.id or
              (post.thread_id == ^thread.id and
                 fragment(
                   "COALESCE(lower(trim(?)), '') NOT IN ('sage', 'polite sage')",
                   post.email
                 )),
          select: max(post.inserted_at)
        )
        |> repo.one()

      repo.update_all(
        from(post in Post, where: post.id == ^thread.id),
        set: [bump_at: bump_at || thread.inserted_at || now]
      )
    else
      if should_bump do
        repo.update_all(
          from(post in Post, where: post.id == ^thread.id),
          set: [bump_at: now]
        )
      else
        {0, nil}
      end
    end

    :ok
  end

  defp bump_allowed?(thread, config, repo) do
    if config.reply_limit in [0, nil] do
      true
    else
      replies =
        repo.aggregate(from(post in Post, where: post.thread_id == ^thread.id), :count, :id)

      replies + 1 < config.reply_limit
    end
  end

  defp maybe_recalculate_thread_bump_after_delete(%Post{thread_id: nil}, _config, _repo), do: :ok

  defp maybe_recalculate_thread_bump_after_delete(
         %Post{board_id: board_id, thread_id: thread_id},
         config,
         repo
       ) do
    if config.anti_bump_flood do
      board = %BoardRecord{id: board_id}
      recalculate_thread_bump(board, thread_id, config: config, repo: repo)
    else
      :ok
    end
  end

  defp maybe_cycle_thread(_board, nil, _config, _repo), do: :ok

  defp maybe_cycle_thread(_board, thread, config, repo) do
    if thread.cycle and config.cycle_limit not in [0, nil] do
      replies =
        repo.all(
          from post in Post,
            where: post.thread_id == ^thread.id,
            order_by: [desc: post.inserted_at, desc: post.id],
            offset: ^config.cycle_limit,
            select: post.id
        )

      if replies != [] do
        repo.delete_all(from post in Post, where: post.id in ^replies)
      end
    end

    :ok
  end

  defp build_thread_summaries([], _board, _config, _repo, _opts), do: []

  defp build_thread_summaries(threads, board, config, repo, opts) do
    include_replies = Keyword.get(opts, :include_replies, true)

    Enum.map(threads, fn thread ->
      stats = thread_summary_stats(thread)
      preview_count = if include_replies, do: thread_preview_count(thread, config), else: 0

      FragmentCache.fetch_or_store(
        thread_summary_cache_key(thread, stats, preview_count, include_replies, config),
        fn ->
          replies =
            if include_replies do
              fetch_preview_replies(repo, board.id, thread.id, preview_count)
            else
              []
            end

          build_thread_summary(thread, replies, stats, config)
        end
      )
    end)
  end

  defp fetch_preview_replies(repo, board_id, thread_id, preview_count)
       when is_integer(preview_count) and preview_count > 0 do
    repo.all(
      from post in Post,
        where: post.board_id == ^board_id and post.thread_id == ^thread_id,
        order_by: [desc: post.inserted_at, desc: post.id],
        limit: ^preview_count
    )
    |> repo.preload(:extra_files)
    |> Enum.reverse()
  end

  defp fetch_preview_replies(_repo, _board_id, _thread_id, _preview_count), do: []

  defp build_thread_summary(thread, replies, stats, config) do
    reply_count = stats.reply_count
    image_count = stats.image_count
    last_modified = latest_activity_at(stats.last_reply_at, thread.bump_at, thread.inserted_at)

    %{
      thread: thread,
      replies: replies,
      reply_count: reply_count,
      has_noko50: reply_count >= config.noko50_min,
      last_count: config.noko50_count,
      image_count: image_count,
      omitted_posts: max(reply_count - length(replies), 0),
      omitted_images:
        max(
          image_count - post_image_count(thread) -
            Enum.sum(Enum.map(replies, &post_image_count/1)),
          0
        ),
      last_modified: last_modified
    }
  end

  defp thread_summary_cache_key(thread, stats, preview_count, include_replies, config) do
    {
      :thread_summary,
      thread.id,
      include_replies,
      preview_count,
      config.noko50_min,
      config.noko50_count,
      thread.updated_at,
      thread.bump_at,
      stats.reply_count,
      stats.last_reply_at,
      stats.image_count
    }
  end

  defp latest_activity_at(reply_inserted_at, bump_at, inserted_at) do
    [reply_inserted_at, bump_at, inserted_at]
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&DateTime.to_unix/1)
  end

  defp thread_preview_count(%Post{sticky: true}, config) do
    sticky_preview = Map.get(config, :threads_preview_sticky, config.threads_preview)

    if is_integer(sticky_preview) and sticky_preview >= 0 do
      sticky_preview
    else
      config.threads_preview
    end
  end

  defp thread_preview_count(_thread, config), do: config.threads_preview

  defp thread_summary_stats(thread) do
    %{
      reply_count: thread.cached_reply_count || 0,
      last_reply_at: thread.cached_last_reply_at,
      image_count: cached_thread_image_count(thread)
    }
  end

  defp cached_thread_image_count(%Post{} = thread) do
    cached = thread.cached_image_count
    minimum = post_image_count(thread)

    if is_integer(cached) and cached >= minimum do
      cached
    else
      minimum
    end
  end

  defp thread_metrics(repo, board_id, thread_id) do
    reply_stats =
      repo.one(
        from post in Post,
          where: post.board_id == ^board_id and post.thread_id == ^thread_id,
          select: %{
            reply_count: count(post.id),
            last_reply_at: max(post.inserted_at)
          }
      ) || %{reply_count: 0, last_reply_at: nil}

    primary_image_count =
      repo.aggregate(
        from(post in Post,
          where:
            post.board_id == ^board_id and
              (post.id == ^thread_id or post.thread_id == ^thread_id) and
              not is_nil(post.file_path) and post.file_path != "deleted" and
              like(post.file_type, "image/%")
        ),
        :count,
        :id
      )

    extra_image_count =
      repo.aggregate(
        from(post_file in PostFile,
          join: post in Post,
          on: post_file.post_id == post.id,
          where:
            post.board_id == ^board_id and
              (post.id == ^thread_id or post.thread_id == ^thread_id) and
              not is_nil(post_file.file_path) and post_file.file_path != "deleted" and
              like(post_file.file_type, "image/%")
        ),
        :count,
        :id
      )

    %{
      reply_count: reply_stats.reply_count || 0,
      last_reply_at: reply_stats.last_reply_at,
      image_count: (primary_image_count || 0) + (extra_image_count || 0)
    }
  end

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
    |> Enum.reject(&is_nil/1)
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
    |> Enum.reject(&is_nil/1)
  end

  defp image_count(post), do: if(image_post?(post), do: 1, else: 0)

  defp post_image_count(post) do
    image_count(post) +
      Enum.count(extra_files(post), fn file ->
        is_binary(file.file_type) and String.starts_with?(file.file_type, "image/")
      end)
  end

  defp image_post?(%Post{file_path: file_path, file_type: file_type}) do
    is_binary(file_path) and file_path != "" and is_binary(file_type) and
      String.starts_with?(file_type, "image/")
  end

  defp extra_files(%{extra_files: %Ecto.Association.NotLoaded{}}), do: []
  defp extra_files(%{extra_files: files}) when is_list(files), do: files
  defp extra_files(_post), do: []

  defp build_pages(board, total_pages, config) do
    for num <- 1..total_pages do
      %{
        num: num,
        link: ThreadPaths.board_page_path(board, num, config)
      }
    end
  end

  defp build_catalog_pages(board, total_pages, config) do
    for num <- 1..total_pages do
      %{
        num: num,
        link: ThreadPaths.catalog_page_path(board, num, config)
      }
    end
  end

  defp maybe_slugify(attrs, config) do
    if config.slugify do
      source = trim_to_nil(attrs["subject"]) || trim_to_nil(attrs["body"]) || ""

      source
      |> String.downcase()
      |> String.replace(~r/<[^>]+>/, "")
      |> String.replace(~r/[^a-z0-9]+/u, "-")
      |> String.trim("-")
      |> String.slice(0, config.slug_max_size)
      |> case do
        "" -> nil
        slug -> slug
      end
    else
      nil
    end
  end

  defp normalize_moderation_post_update(post, attrs, config) do
    attrs =
      attrs
      |> Map.take(["name", "email", "subject", "body"])
      |> normalize_post_text(config)

    slug =
      if is_nil(post.thread_id) do
        maybe_slugify(
          %{
            "subject" => Map.get(attrs, "subject", post.subject),
            "body" => Map.get(attrs, "body", post.body)
          },
          config
        )
      else
        post.slug
      end

    {:ok, Map.put(attrs, "slug", slug)}
  end

  defp apply_search_filter(query, term) do
    case parse_search_filter(term) do
      {:id, id} ->
        from post in query, where: post.id == ^id

      {:thread, thread_id} ->
        from post in query, where: post.id == ^thread_id or post.thread_id == ^thread_id

      {:subject, value} ->
        apply_field_search(query, :subject, value)

      {:name, value} ->
        apply_field_search(query, :name, value)

      {:generic, value} ->
        apply_generic_search(query, value)
    end
  end

  defp extract_search_query_parts(value) do
    pattern = ~r/(^|\s)(\w+):("(.*)?"|[^\s]*)/u

    Regex.scan(pattern, value, capture: :all_but_first)
    |> Enum.reduce({value, %{}}, fn captures, {current, filters} ->
      [prefix, name, raw_value | rest] = captures
      quoted_value = List.first(rest)
      filter_name = String.downcase(name)
      filter_value = if quoted_value not in [nil, ""], do: quoted_value, else: raw_value

      if filter_name in ["id", "thread", "subject", "name"] do
        {
          current
          |> String.replace(prefix <> name <> ":" <> raw_value, prefix, global: false)
          |> String.trim(),
          Map.put(filters, filter_name, String.trim(filter_value))
        }
      else
        {current, filters}
      end
    end)
  end

  defp search_query_too_broad?(query_text, filters) do
    filters == %{} and not Regex.match?(~r/[^*^\s]/u, query_text || "")
  end

  defp search_term_count(query_text, filters) do
    [query_text | Map.values(filters)]
    |> Enum.flat_map(&tokenize_search_terms/1)
    |> Enum.count(&(String.trim(&1) != ""))
  end

  defp apply_search_text(query, nil), do: query
  defp apply_search_text(query, ""), do: query

  defp apply_search_text(query, value) do
    Enum.reduce(search_patterns(value), query, fn pattern, scoped_query ->
      from post in scoped_query, where: ilike(post.body, ^pattern)
    end)
  end

  defp apply_search_filters(query, filters) do
    Enum.reduce(filters, query, fn
      {"id", value}, scoped_query ->
        case Integer.parse(value) do
          {public_id, ""} -> from post in scoped_query, where: post.public_id == ^public_id
          _ -> scoped_query
        end

      {"thread", value}, scoped_query ->
        case Integer.parse(value) do
          {thread_public_id, ""} ->
            from post in scoped_query,
              left_join: thread in Post,
              on: thread.id == coalesce(post.thread_id, post.id),
              where: thread.public_id == ^thread_public_id

          _ ->
            scoped_query
        end

      {"subject", value}, scoped_query ->
        from post in scoped_query,
          where: fragment("lower(coalesce(?, '')) = lower(?)", post.subject, ^value)

      {"name", value}, scoped_query ->
        from post in scoped_query,
          where: fragment("lower(coalesce(?, '')) = lower(?)", post.name, ^value)

      {_unknown, _value}, scoped_query ->
        scoped_query
    end)
  end

  defp parse_search_filter(term) do
    case Regex.run(~r/^(id|thread|subject|name):(.*)$/u, term, capture: :all_but_first) do
      ["id", id] ->
        case Integer.parse(String.trim(id)) do
          {value, ""} -> {:id, value}
          _ -> {:generic, term}
        end

      ["thread", id] ->
        case Integer.parse(String.trim(id)) do
          {value, ""} -> {:thread, value}
          _ -> {:generic, term}
        end

      ["subject", value] ->
        {:subject, String.trim(value)}

      ["name", value] ->
        {:name, String.trim(value)}

      _ ->
        {:generic, term}
    end
  end

  defp apply_field_search(query, field_name, value) do
    Enum.reduce(search_patterns(value), query, fn pattern, scoped_query ->
      from post in scoped_query, where: ilike(field(post, ^field_name), ^pattern)
    end)
  end

  defp apply_generic_search(query, value) do
    Enum.reduce(search_patterns(value), query, fn pattern, scoped_query ->
      from post in scoped_query,
        where:
          ilike(post.body, ^pattern) or ilike(post.subject, ^pattern) or
            ilike(post.name, ^pattern)
    end)
  end

  defp search_patterns(value) do
    value
    |> tokenize_search_terms()
    |> Enum.map(&wildcard_pattern/1)
  end

  defp tokenize_search_terms(value) do
    matches = Regex.scan(~r/"([^\"]+)"|(\S+)/u, value, capture: :all_but_first)

    terms =
      Enum.map(matches, fn captures ->
        Enum.find(captures, &(&1 not in [nil, ""]))
      end)

    if terms == [] do
      [String.trim(value)]
    else
      Enum.reject(terms, &(&1 == ""))
    end
  end

  defp wildcard_pattern(term) do
    escaped =
      term
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")
      |> String.replace("*", "%")
      |> String.replace("?", "_")

    "%#{escaped}%"
  end

  defp validate_delete_password(%Post{} = post, provided_password),
    do: validate_post_password(post, provided_password)

  defp validate_post_password(%Post{password: stored_password}, provided_password) do
    stored_password = trim_to_nil(stored_password)
    provided_password = trim_to_nil(provided_password)

    cond do
      is_nil(stored_password) or is_nil(provided_password) ->
        {:error, :invalid_password}

      Eirinchan.CredentialHash.verify(provided_password, stored_password, :post_delete) ->
        :ok

      true ->
        {:error, :invalid_password}
    end
  end

  defp timed(fun) when is_function(fun, 0) do
    started_at = System.monotonic_time(:microsecond)
    result = fun.()
    {System.monotonic_time(:microsecond) - started_at, result}
  end

  defp maybe_log_slow_post(board, attrs, total_started_at, timings, result, config, failure_stage) do
    total_us = System.monotonic_time(:microsecond) - total_started_at

    validation_us =
      timings.request_guards_us +
        timings.metadata_us +
        timings.antispam_us +
        timings.validation_base_us +
        timings.validation_queries_us

    if total_us >= @slow_post_log_ms * 1000 do
      LogSystem.log(
        :info,
        "post.performance",
        "post.performance",
        %{
          board: board.uri,
          outcome: slow_post_outcome(result),
          failure_stage: failure_stage,
          total_ms: round(total_us / 1000),
          generation_strategy: config.generation_strategy,
          upload_prepare_ms: round(timings.prepare_us / 1000),
          validation_ms: round(max(validation_us, 0) / 1000),
          request_guards_ms: round(max(timings.request_guards_us, 0) / 1000),
          metadata_ms: round(max(timings.metadata_us, 0) / 1000),
          antispam_ms: round(max(timings.antispam_us, 0) / 1000),
          validation_base_ms: round(max(timings.validation_base_us, 0) / 1000),
          validation_queries_ms: round(max(timings.validation_queries_us, 0) / 1000),
          dnsbl_ms: round(max(timings.dnsbl_us, 0) / 1000),
          thread_lookup_ms: round(max(timings.thread_lookup_us, 0) / 1000),
          reply_limit_ms: round(max(timings.reply_limit_us, 0) / 1000),
          image_limit_ms: round(max(timings.image_limit_us, 0) / 1000),
          duplicate_upload_ms: round(max(timings.duplicate_upload_us, 0) / 1000),
          persistence_ms:
            if(is_integer(timings.persistence_us),
              do: round(timings.persistence_us / 1000),
              else: nil
            ),
          pruning_ms: round(max(timings.pruning_us, 0) / 1000),
          build_dispatch_ms: round(max(timings.build_dispatch_us, 0) / 1000),
          upload_count: attrs |> Map.get("__upload_entries__", []) |> length(),
          video_upload: has_video_upload?(attrs)
        },
        config
      )
    end

    :ok
  end

  defp slow_post_outcome({:ok, _post, _meta}), do: "ok"
  defp slow_post_outcome({:error, reason}) when is_atom(reason), do: Atom.to_string(reason)
  defp slow_post_outcome({:error, _changeset}), do: "changeset"
  defp slow_post_outcome(_result), do: "unknown"

  defp timed_continue({:error, _} = error, _fun), do: {0, error}
  defp timed_continue(_context, fun) when is_function(fun, 0), do: timed(fun)

  defp timed_continue({:ok, context}, fun) when is_function(fun, 1),
    do: timed(fn -> fun.(context) end)

  defp timed_continue(context, fun) when is_function(fun, 1), do: timed(fn -> fun.(context) end)

  defp validation_failure_stage(stages) when is_list(stages) do
    case Enum.find(stages, fn {_stage, result} -> match?({:error, _}, result) end) do
      {stage, _result} -> stage
      nil -> nil
    end
  end

  defp has_video_upload?(attrs) do
    attrs
    |> Map.get("__upload_entries__", [])
    |> Enum.any?(fn %{metadata: metadata} ->
      Map.get(metadata, :ext) in [".webm", ".mp4"]
    end)
  end
end
