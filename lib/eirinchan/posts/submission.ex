defmodule Eirinchan.Posts.Submission do
  @moduledoc """
  Ordered admission, preparation, and publication of a single post.
  Upload attempts are charged before media work. For text, persistence rechecks
  admission and accounts for successful inserts under the transaction lock.
  """

  require Logger
  alias Eirinchan.{Antispam, Build, Polls, Repo}

  alias Eirinchan.Posts.{
    Flags,
    Metadata,
    Persistence,
    RequestGuards,
    Text,
    ThreadLookup,
    UploadPreparation,
    Validation
  }

  alias Eirinchan.Posts.Submission.Timing

  @derive {Inspect, only: [:thread_id, :upload?, :timings]}
  defstruct [
    :board,
    :config,
    :request,
    :repo,
    :attrs,
    :thread_id,
    :thread,
    :post,
    :upload?,
    :preparer,
    :now,
    :started,
    timings: %{}
  ]

  def create(board, attrs, config, opts, prune) do
    started = System.monotonic_time(:microsecond)

    with {:ok, attrs} <- UploadPreparation.normalize_embed(attrs, config),
         submission = new(board, attrs, config, opts, started),
         {:ok, prepared} <- admit(submission) do
      try do
        publish(prepared, prune)
      after
        prepared.preparer.cleanup_uploads(prepared.attrs)
      end
    end
  end

  defp new(board, attrs, config, opts, started) do
    %__MODULE__{
      board: board,
      config: config,
      attrs: attrs,
      thread_id: thread_id(attrs["thread"]),
      upload?:
        UploadPreparation.has_upload?(attrs) or
          UploadPreparation.remote_upload_requested?(attrs),
      request: Keyword.get(opts, :request, %{}),
      repo: Keyword.get(opts, :repo, Repo),
      preparer: Keyword.get(opts, :upload_preparer, UploadPreparation),
      now: DateTime.utc_now(),
      started: started
    }
  end

  defp admit(submission) do
    run(submission,
      request_guards: &request_guards/1,
      thread_lookup: &lookup/1,
      thread_lock: &RequestGuards.validate_thread_lock(&1.thread, &1.request, &1.board),
      validation_base: &body/1,
      abuse_guards: &abuse_guards/1,
      dnsbl: &RequestGuards.validate_dnsbl(&1.attrs, &1.request, &1.config),
      upload_preflight: &preflight/1,
      metadata: &metadata/1,
      antispam: &antispam/1,
      reply_limit: &Validation.validate_reply_limit(&1.board, &1.thread, &1.config, &1.repo),
      attempt_accounting: &reserve_attempt/1,
      upload_prepare: &prepare/1
    )
  end

  defp publish(prepared, prune) do
    with {:ok, s} <-
           run(prepared,
             media_validation: &media/1,
             image_limit:
               &Validation.validate_image_limit(&1.board, &1.thread, &1.attrs, &1.config, &1.repo),
             duplicate_upload:
               &Validation.validate_duplicate_upload(
                 &1.board,
                 &1.thread,
                 &1.attrs,
                 &1.config,
                 &1.repo
               ),
             image_filters: &Antispam.check_images/1,
             persistence: &persist/1
           ) do
      # Neither pruning nor build dispatch holds the posting transaction open.
      pruning = after_commit(:prune, fn -> prune.(s.board, s.post, s.config, s.repo) end)

      dispatch =
        after_commit(:publish, fn -> Build.publish_post(s.board, s.post, s.config, s.repo) end)

      Timing.log(s, nil, :ok, pruning, dispatch)
      {:ok, s.post, %{noko: false}}
    end
  end

  defp after_commit(stage, fun) do
    {elapsed, result} = :timer.tc(fun)
    if match?({:error, _}, result), do: Logger.error("Committed post failed #{stage}")
    elapsed
  rescue
    error ->
      Logger.error("Committed post failed #{stage} (#{inspect(error.__struct__)})")
      0
  catch
    kind, _ ->
      Logger.error("Committed post failed #{stage} (#{kind})")
      0
  end

  # Guards return :ok. Only stages that produce data replace the submission.
  # Retain elapsed times, never a list of intermediate payloads.
  defp run(s, []), do: {:ok, s}

  defp run(s, [{name, step} | rest]) do
    {elapsed, result} = :timer.tc(step, [s])

    timings = Map.put(s.timings, name, elapsed)

    case result do
      :ok ->
        run(%{s | timings: timings}, rest)

      {:ok, %__MODULE__{} = next} ->
        run(%{next | timings: timings}, rest)

      {:error, reason} = error ->
        Timing.log(%{s | timings: timings}, name, reason)
        error
    end
  end

  defp thread_id(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      id -> id
    end
  end

  defp thread_id(value), do: value

  defp request_guards(%{attrs: attrs, request: request, config: config, board: board} = s) do
    op? = is_nil(s.thread_id)

    with :ok <- RequestGuards.validate_post_button(op?, attrs, config),
         :ok <- RequestGuards.validate_referer(request, config, board),
         :ok <- RequestGuards.validate_hidden_input(attrs, config, request, board),
         :ok <- RequestGuards.validate_antispam_question(op?, attrs, config, request, board),
         :ok <- RequestGuards.validate_captcha(attrs, config, request, board, op?, repo: s.repo) do
      RequestGuards.validate_board_lock(config, request, board)
    end
  end

  defp lookup(s) do
    with {:ok, thread} <- ThreadLookup.fetch_thread(s.board, s.thread_id, s.repo),
         do: {:ok, %{s | thread: thread}}
  end

  defp body(s) do
    with :ok <- Validation.validate_body(is_nil(s.thread), s.attrs, s.config),
         :ok <- Validation.validate_body_limits(s.attrs, s.config),
         {:ok, _} <- Polls.Command.parse(s.attrs["body"]),
         do: :ok
  end

  defp abuse_guards(s) do
    with :ok <- RequestGuards.validate_ipaccess(s.attrs, s.request, s.config, s.board),
         do: RequestGuards.validate_ban(s.attrs, s.request, s.board, s.config)
  end

  defp preflight(s) do
    with :ok <-
           Validation.validate_upload_preflight(is_nil(s.thread), s.attrs, s.config, s.request),
         do: RequestGuards.validate_ipaccess_time(s.attrs, s.request, s.config, repo: s.repo)
  end

  defp metadata(s) do
    with {:ok, attrs} <- Metadata.normalize(s.attrs, s.config, s.request, is_nil(s.thread)),
         {:ok, attrs} <- Flags.normalize(Text.normalize(attrs, s.config), s.config, s.request),
         {:ok, attrs} <- Polls.attach(attrs),
         do: {:ok, %{s | attrs: attrs}}
  end

  defp antispam(s) do
    with :ok <- Polls.check_creation(s.attrs, s.request, s.config, s.repo),
         request = Antispam.Filter.prepare(s.attrs, s.request, s.config),
         :ok <-
           Antispam.check_post(s.board, s.attrs, request, s.config,
             repo: s.repo,
             prepared: true,
             preview: true
           ),
         do: {:ok, %{s | request: request}}
  end

  defp reserve_attempt(%{upload?: false}), do: :ok

  defp reserve_attempt(s),
    do:
      Antispam.reserve_upload_attempt(s.board, s.attrs, s.request, s.config,
        repo: s.repo,
        prepared: true
      )

  defp prepare(s) do
    with {:ok, attrs} <- s.preparer.prepare_uploads(s.attrs, s.config, op?: is_nil(s.thread)),
         do: {:ok, %{s | attrs: attrs}}
  end

  defp media(s) do
    with :ok <- Validation.validate_upload(is_nil(s.thread), s.attrs, s.config, s.request),
         :ok <- Validation.validate_image_dimensions(s.attrs, s.config),
         do: RequestGuards.validate_ipaccess_upload(s.attrs, s.request, s.config, s.board)
  end

  defp persist(s) do
    with {:ok, post} <- Persistence.create(s), do: {:ok, %{s | post: post}}
  end
end
