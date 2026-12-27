defmodule EirinchanWeb.PostController do
  use EirinchanWeb, :controller

  require Logger

  alias Eirinchan.Antispam
  alias Eirinchan.Bans
  alias Eirinchan.Boards
  alias Eirinchan.Command
  alias Eirinchan.EventLog
  alias Eirinchan.Feedback.Submission, as: FeedbackSubmission
  alias Eirinchan.IpAccessAuth
  alias Eirinchan.ModerationLog
  alias Eirinchan.PostOwnership
  alias Eirinchan.Posts
  alias Eirinchan.Posts.PublicIds
  alias Eirinchan.Posts.RequestGuards
  alias Eirinchan.Posts.ThreadLookup
  alias Eirinchan.Posts.Validation
  alias Eirinchan.Repo
  alias Eirinchan.Reports
  alias Eirinchan.Statistics
  alias Eirinchan.Statistics.PostOutcomes
  alias Eirinchan.ThreadWatcher
  alias Eirinchan.ThreadPaths
  alias EirinchanWeb.Announcements
  alias EirinchanWeb.BoardChrome
  alias EirinchanWeb.CookiePolicy
  alias EirinchanWeb.PostView
  alias EirinchanWeb.PublicControllerHelpers
  alias EirinchanWeb.RequestMeta
  alias EirinchanWeb.ShowYous

  plug EirinchanWeb.Plugs.LoadBoard

  def create(conn, params) do
    do_create(conn, params)
  end

  def create_json(conn, params) do
    conn
    |> assign(:post_response_format, :json)
    |> do_create(params)
  end

  # Advisory only. The actual upload still goes through every posting guard.
  def check_upload(conn, params) do
    board = conn.assigns.current_board
    config = conn.assigns.current_board_config
    request = post_request(conn)
    conn = put_resp_header(conn, "cache-control", "private, no-store")
    flag = if is_binary(params["user_flag"]), do: params["user_flag"], else: ""
    thread_id = if params["thread"] != "", do: params["thread"]
    count = params["image_count"]

    image_count =
      if is_binary(count) and count =~ ~r/\A[0-9]{1,8}\z/, do: String.to_integer(count), else: 0

    # Keep the thread out of attrs so the text-only reply exemption never applies to files.
    entries = if image_count > 0, do: [%{metadata: %{file_type: "image/"}}], else: []
    attrs = %{"user_flag" => flag, "__upload_entries__" => entries}

    with :ok <- RequestGuards.validate_board_lock(config, request, board),
         :ok <- RequestGuards.validate_ipaccess(attrs, request, config, board),
         :ok <- RequestGuards.validate_ban(attrs, request, board, config),
         :ok <- RequestGuards.validate_ipaccess_time(attrs, request, config),
         :ok <- RequestGuards.validate_ipaccess_upload(attrs, request, config, board),
         :ok <- Validation.validate_multi_upload(params["multi_op"] == "true", request),
         {:ok, thread} <- ThreadLookup.fetch_thread(board, thread_id, Repo),
         :ok <- RequestGuards.validate_thread_lock(thread, request, board),
         :ok <- Validation.validate_reply_limit(board, thread, config, Repo),
         :ok <- Validation.validate_image_count(board, thread, image_count, config, Repo) do
      json(conn, %{allowed: true})
    else
      {:error, reason} ->
        conn
        |> PostOutcomes.mark(:check, reason, true)
        |> put_status(error_status(reason))
        |> json(%{error_code: reason, error: error_message(reason, config)})
    end
  end

  defp post_request(conn) do
    RequestMeta.access_identity(conn)
    |> Map.merge(%{
      referer: List.first(get_req_header(conn, "referer")),
      forwarded_for: RequestMeta.forwarded_for(conn),
      user_agent: List.first(get_req_header(conn, "user-agent")),
      moderator: conn.assigns[:current_moderator]
    })
  end

  defp do_create(conn, params) do
    params = normalize_legacy_params(conn, params)
    board = conn.assigns.current_board
    config = conn.assigns.current_board_config

    request = post_request(conn)

    case branch(params) do
      :report ->
        with :ok <- Antispam.reserve_public_action(board, :report, params, request, config),
             {:ok, report} <-
               Reports.create_report(board, params,
                 remote_ip: RequestMeta.effective_remote_ip(conn),
                 config: config
               ) do
          respond_reported(conn, board, report, params)
        else
          {:error, reason} when is_atom(reason) ->
            respond_error(
              conn,
              reason,
              error_status(reason),
              error_message(reason, config),
              config
            )

          {:error, %Ecto.Changeset{} = changeset} ->
            respond_changeset_error(conn, changeset)
        end

      :delete ->
        delete_file_only = delete_file_only?(params)

        with :ok <- Antispam.reserve_public_action(board, :delete, params, request, config),
             {:ok, deletion_reservation} <-
               reserve_post_deletion(board, request, config, delete_file_only) do
          delete_action =
            if delete_file_only do
              Posts.public_delete_post_files(
                board,
                params["delete_post_id"],
                params["password"],
                config: config
              )
            else
              Posts.delete_post(board, params["delete_post_id"], params["password"],
                config: config
              )
            end

          case delete_action do
            {:ok, result} when delete_file_only ->
              _ = log_public_delete_action(conn, board, result, :delete_file)
              respond_deleted_file(conn, board, result, params)

            {:ok, result} ->
              _ = log_public_delete_action(conn, board, result, :delete_post)
              respond_deleted(conn, board, result, params)

            {:error, reason} when is_atom(reason) ->
              _ = release_post_deletion(deletion_reservation)

              respond_error(
                conn,
                reason,
                error_status(reason),
                error_message(reason, config),
                config
              )

            {:error, %Ecto.Changeset{} = changeset} ->
              _ = release_post_deletion(deletion_reservation)
              respond_changeset_error(conn, changeset)
          end
        else
          {:error, reason} when is_atom(reason) ->
            respond_error(
              conn,
              reason,
              error_status(reason),
              error_message(reason, config),
              config
            )
        end

      :appeal ->
        case Bans.create_appeal_for_request(
               params["appeal_ban_id"] || params["ban_id"],
               params,
               board,
               request.remote_ip,
               Keyword.put(Eirinchan.BanCookie.match_options(request), :config, config)
             ) do
          {:ok, appeal} ->
            respond_appealed(conn, board, appeal, params, request, config)

          {:error, :not_found} ->
            respond_appeal_error(conn, board, request, config, :not_found)

          {:error, reason}
          when reason in [:appeals_disabled, :appeal_too_short, :appeal_pending, :appeal_limit] ->
            respond_appeal_error(conn, board, request, config, reason)

          {:error, %Ecto.Changeset{} = changeset} ->
            respond_changeset_error(conn, changeset)
        end

      :feedback ->
        {:ok, attrs} = FeedbackSubmission.command_attrs(params)

        case FeedbackSubmission.submit(attrs, request, source: :post_command) do
          {:ok, _entry} ->
            respond_feedback_submitted(conn, board, params)

          {:error, %Ecto.Changeset{} = changeset} ->
            respond_changeset_error(conn, changeset)

          {:error, reason, message} ->
            EventLog.log(conn, "feedback.rejected", %{outcome: Atom.to_string(reason)})

            status =
              if reason == :rate_limited, do: :too_many_requests, else: :unprocessable_entity

            respond_error(conn, :feedback, status, message, config)
        end

      :post ->
        result = Posts.create_public_post(board, params, config: config, request: request)

        outcome =
          case result do
            {:ok, _, _} -> :accepted
            {:error, %Ecto.Changeset{}} -> :changeset
            {:error, reason} -> reason
          end

        conn =
          PostOutcomes.mark(
            conn,
            :post,
            outcome,
            Eirinchan.Posts.UploadPreparation.has_upload?(params)
          )

        case result do
          {:ok, post, meta} ->
            respond_created(conn, board, post, params, meta)

          {:error, :banned} ->
            respond_banned(conn, board, request, config)

          {:error, reason} when is_atom(reason) ->
            respond_error(
              conn,
              reason,
              error_status(reason),
              error_message(reason, config),
              config
            )

          {:error, %Ecto.Changeset{} = changeset} ->
            respond_changeset_error(conn, changeset)
        end
    end
  end

  defp respond_feedback_submitted(conn, board, params) do
    if json_response?(conn, params) do
      json(conn, %{status: "ok", feedback_submitted: true})
    else
      draft_key =
        Enum.find([params["thread_id"], params["thread"]], fn value ->
          is_binary(value) and Regex.match?(~r/\A[0-9]{1,20}\z/, value)
        end) || "new"

      conn = put_post_success_cookie(conn, board, draft_key)

      assigns =
        PublicControllerHelpers.public_page_assigns(conn, "active-page", "feedback",
          include_global_message: false
        )
        |> Keyword.merge(layout: false, return_path: "/#{board.uri}")
        |> Keyword.update!(:javascript_urls, &(&1 ++ ["/js/feedback-submitted.js"]))

      render(conn, :feedback_submitted, assigns)
    end
  end

  defp respond_created(conn, board, post, params, meta) do
    thread_id = post.thread_id || post.id

    public_thread_id =
      if post.thread_id, do: public_thread_id(board, thread_id), else: PublicIds.public_id(post)

    config = conn.assigns.current_board_config
    _ = maybe_record_post_ownership(conn, post)
    watcher_metrics = maybe_watch_thread_on_reply(conn, board, post)
    draft_key = if post.thread_id, do: public_thread_id, else: "new"
    conn = put_post_success_cookie(conn, board, draft_key)
    op? = is_nil(post.thread_id)

    redirect_path =
      cond do
        op? ->
          thread_redirect_path(board, post, thread_id, config)

        true ->
          suffix = if post.thread_id, do: "#p#{PublicIds.public_id(post)}", else: ""
          "#{thread_redirect_path(board, post, thread_id, config)}#{suffix}"
      end

    if json_response?(conn, params) do
      {board_page_num, board_page_path} =
        if post.thread_id do
          current_thread_page_state(board, thread_id, config)
        else
          {1, "/#{board.uri}"}
        end

      payload = %{
        id: PublicIds.public_id(post),
        thread_id: public_thread_id,
        redirect: redirect_path,
        board_page_num: board_page_num,
        board_page_path: board_page_path,
        noko: meta.noko,
        fragment_kind: if(post.thread_id, do: "reply", else: "thread"),
        watcher_count: watcher_metrics.watcher_count,
        watcher_unread_count: watcher_metrics.watcher_unread_count,
        watcher_you_count: watcher_metrics.watcher_you_count
      }

      payload =
        if post.thread_id do
          case Posts.get_post_by_internal_id(board, thread_id) do
            {:ok, thread} ->
              owned_post_ids = ajax_reply_owned_post_ids(conn, board, post)

              Map.put(
                payload,
                :html,
                PostView.reply_html(
                  post,
                  board,
                  thread,
                  config,
                  conn.assigns[:current_moderator],
                  conn.assigns[:secure_manage_token],
                  %{},
                  owned_post_ids,
                  ShowYous.enabled?(conn),
                  conn.assigns[:mobile_client?] || false
                )
              )

            _ ->
              payload
          end
        else
          payload
        end

      json(conn, payload)
    else
      redirect(conn, to: redirect_path)
    end
  end

  defp maybe_record_post_ownership(conn, post) do
    case conn.assigns[:browser_ref] do
      browser_ref when is_binary(browser_ref) -> PostOwnership.record(browser_ref, post.id)
      _ -> :ok
    end
  end

  defp reserve_post_deletion(_board, _request, _config, true), do: {:ok, nil}

  defp reserve_post_deletion(board, request, config, false) do
    if Map.get(request, :moderator) do
      {:ok, nil}
    else
      case Antispam.reserve_configured_public_activity("post_delete", request, config,
             board_id: board.id
           ) do
        {:ok, reservation} -> {:ok, reservation}
        {:error, :rate_limited} -> {:error, :too_many_deletions}
        {:error, _reason} -> {:error, :antispam}
      end
    end
  end

  defp release_post_deletion(nil), do: :ok
  defp release_post_deletion(reservation), do: Antispam.release_public_activity(reservation)

  defp ajax_reply_owned_post_ids(conn, board, post) do
    if ShowYous.enabled?(conn) do
      quoted_public_ids =
        post.body
        |> quoted_post_ids()

      quoted_posts =
        board
        |> Posts.public_posts_map(quoted_public_ids)
        |> Map.values()

      ShowYous.owned_post_ids(conn, quoted_posts ++ [post])
    else
      MapSet.new()
    end
  end

  defp quoted_post_ids(body) when is_binary(body) do
    Regex.scan(~r/>>(\d+)/u, body)
    |> Enum.map(fn [_, id] -> String.to_integer(id) end)
    |> Enum.uniq()
  end

  defp quoted_post_ids(_body), do: []

  defp log_public_delete_action(conn, board, result, action) do
    text =
      case {action, result} do
        {:delete_post, %{deleted_post_id: post_id}} ->
          "Self-deleted post No. #{post_id}"

        {:delete_file, %{public_id: post_id}} ->
          "Self-deleted files from post No. #{post_id}"

        {:delete_file, %{id: post_id}} ->
          "Self-deleted files from post No. #{post_id}"

        _ ->
          nil
      end

    if is_binary(text) do
      ModerationLog.log_action(%{
        actor_ip: RequestMeta.effective_remote_ip(conn) |> normalize_log_ip(),
        board_uri: board.uri,
        text: text
      })
    else
      :ok
    end
  end

  defp normalize_log_ip(nil), do: nil
  defp normalize_log_ip({_, _, _, _} = ip), do: ip |> :inet.ntoa() |> to_string()
  defp normalize_log_ip({_, _, _, _, _, _, _, _} = ip), do: ip |> :inet.ntoa() |> to_string()
  defp normalize_log_ip(ip) when is_binary(ip), do: String.trim(ip)
  defp normalize_log_ip(_), do: nil

  defp maybe_watch_thread_on_reply(conn, board, post) do
    case {conn.assigns[:browser_ref], post.thread_id} do
      {browser_ref, thread_id} when is_binary(browser_ref) and is_integer(thread_id) ->
        _ = ThreadWatcher.activate_for_reply(thread_id, browser_ref)

        _ =
          ThreadWatcher.watch_thread(
            browser_ref,
            board.uri,
            thread_id,
            %{
              last_seen_post_id: post.id,
              activated: false
            },
            max_threads: conn.assigns.current_board_config.watcher_max_threads
          )

        ThreadWatcher.watch_metrics(browser_ref)

      {_browser_ref, thread_id} when is_integer(thread_id) ->
        _ = ThreadWatcher.activate_for_reply(thread_id)
        %{watcher_count: 0, watcher_unread_count: 0, watcher_you_count: 0}

      {browser_ref, _} when is_binary(browser_ref) ->
        ThreadWatcher.watch_metrics(browser_ref)

      _ ->
        %{watcher_count: 0, watcher_unread_count: 0, watcher_you_count: 0}
    end
  end

  defp respond_deleted_file(conn, board, post, params) do
    config = conn.assigns.current_board_config
    thread_id = post.thread_id || post.id

    public_thread_id =
      if post.thread_id, do: public_thread_id(board, thread_id), else: PublicIds.public_id(post)

    redirect_path = thread_redirect_or_board(board, thread_id, params, config)

    if json_response?(conn, params) do
      json(conn, %{
        deleted_post_id: PublicIds.public_id(post),
        thread_id: public_thread_id,
        thread_deleted: false,
        file_deleted_only: true,
        redirect: redirect_path
      })
    else
      redirect(conn, to: redirect_path)
    end
  end

  defp thread_redirect_path(board, %{thread_id: nil} = thread, _thread_id, config) do
    ThreadPaths.thread_path(board, thread, config)
  end

  defp thread_redirect_path(board, _post, thread_id, config) do
    case Posts.get_post_by_internal_id(board, thread_id) do
      {:ok, thread} -> ThreadPaths.thread_path(board, thread, config)
      {:error, :not_found} -> "/#{board.uri}/res/#{public_thread_id(board, thread_id)}.html"
    end
  end

  defp respond_error(conn, reason, status, message, config) do
    log_post_error(reason, status, conn)
    conn = if reason == :media_busy, do: put_resp_header(conn, "retry-after", "2"), else: conn

    conn =
      if reason in [:antispam, :too_many_deletions, :poll_rate_limited],
        do: Statistics.mark_rate_limited(conn, branch(conn.params)),
        else: conn

    if json_response?(conn) do
      payload =
        %{
          error: message,
          error_code: Atom.to_string(reason)
        }
        |> maybe_put_captcha_refresh(reason, config)

      conn
      |> put_status(status)
      |> json(payload)
    else
      if reason == :ipaccess_time do
        assigns =
          PublicControllerHelpers.public_page_assigns(conn, "active-page", "upload-wait",
            include_global_message: false
          )
          |> Keyword.merge(
            layout: false,
            message: message,
            return_path: "/#{conn.assigns.current_board.uri}"
          )
          |> Keyword.update!(:javascript_urls, &(&1 ++ ["/js/upload-wait.js"]))

        conn |> put_status(status) |> render(:upload_wait, assigns)
      else
        conn |> put_status(status) |> text(message)
      end
    end
  end

  defp respond_banned(conn, board, request, config, opts \\ []) do
    message = Keyword.get(opts, :message, error_message(:banned, config))
    appeal_notice = Keyword.get(opts, :appeal_notice)
    appeal_error = Keyword.get(opts, :appeal_error)
    status = Keyword.get(opts, :status, :forbidden)
    if Keyword.get(opts, :log?, true), do: log_post_error(:banned, status, conn)

    context =
      Bans.appeal_context_for_request(board, request.remote_ip, config,
        Eirinchan.BanCookie.match_options(request)
      )

    if json_response?(conn) do
      payload =
        %{
          error: message,
          error_code: "banned",
          banned: true
        }
        |> maybe_put_ban_context(context)

      conn
      |> put_status(status)
      |> json(payload)
    else
      render_banned_page(conn, board, request, config, context,
        status: status,
        appeal_notice: appeal_notice,
        appeal_error: appeal_error
      )
    end
  end

  def auth_ban_page(conn, board, request) do
    config = EirinchanWeb.BoardRuntime.board_config(board, conn)
    context = Bans.appeal_context_for_request(board, request.remote_ip, config,
      Eirinchan.BanCookie.match_options(request))

    conn
    |> put_view(html: EirinchanWeb.PostHTML)
    |> render_banned_page(board, request, config, context, [])
  end

  defp render_banned_page(conn, _board, _request, config, nil, opts) do
    conn
    |> put_status(Keyword.get(opts, :status, :forbidden))
    |> text(Keyword.get(opts, :appeal_error) || error_message(:banned, config))
  end

  defp render_banned_page(conn, board, request, config, context, opts) do
    boards = Boards.list_boards()
    chrome = BoardChrome.for_board(board)

    shell_assigns =
      PublicControllerHelpers.public_shell_assigns(conn, :banned,
        javascript_config: config,
        head_meta_opts: [board_name: board.uri]
      )

    page_assigns = [
      layout: false,
      board: board,
      boards: boards,
      config: config,
      board_chrome: chrome,
      global_message_html:
        Announcements.global_message_html(config, surround_hr: true, board: board),
      current_moderator: conn.assigns[:current_moderator],
      secure_manage_token: conn.assigns[:secure_manage_token],
      global_boardlist_groups:
        BoardChrome.boardlist_groups(boards, chrome.boardlist_groups,
          mobile_client?: conn.assigns[:mobile_client?] || false
        ),
      body_class: PublicControllerHelpers.moderator_body_class(conn, "active-banned"),
      page_title: "Banned!",
      ban: context.ban,
      appeal_context: context,
      remote_ip: context.remote_ip || request.remote_ip,
      appeal_notice: Keyword.get(opts, :appeal_notice),
      appeal_error: Keyword.get(opts, :appeal_error)
    ]

    conn
    |> put_status(Keyword.get(opts, :status, :forbidden))
    |> render(:banned, Keyword.merge(shell_assigns, page_assigns))
  end

  defp maybe_put_ban_context(payload, nil), do: payload

  defp maybe_put_ban_context(payload, context) do
    payload
    |> Map.put(:ban_id, context.ban.id)
    |> Map.put(:appeal_available, Map.get(context, :can_appeal?))
    |> Map.put(:appeal_error, context.appeal_error)
  end

  defp respond_changeset_error(conn, changeset) do
    conn
    |> assign(:post_failure_metadata, %{
      changeset_errors: EirinchanWeb.ChangesetErrors.translate(changeset)
    })
    |> respond_error(
      :changeset,
      :unprocessable_entity,
      error_message(changeset),
      conn.assigns.current_board_config
    )
  end

  defp respond_reported(conn, board, report, params) do
    redirect_path =
      thread_redirect_or_board(board, report.thread_id, params, conn.assigns.current_board_config)

    if json_response?(conn, params) do
      json(conn, %{report_id: report.id, redirect: redirect_path, status: "ok"})
    else
      redirect(conn, to: redirect_path)
    end
  end

  defp respond_appealed(conn, board, appeal, params, request, config) do
    redirect_path = "/#{board.uri}"

    if json_response?(conn, params) do
      json(conn, %{appeal_id: appeal.id, redirect: redirect_path, status: "ok"})
    else
      respond_banned(conn, board, request, config,
        status: :ok,
        log?: false,
        appeal_notice: "Your appeal has been submitted."
      )
    end
  end

  defp respond_appeal_error(conn, board, request, config, reason) do
    message = appeal_error_message(reason)
    status = appeal_error_status(reason)

    if json_response?(conn) do
      conn
      |> put_status(status)
      |> json(%{error: message, error_code: Atom.to_string(reason)})
    else
      respond_banned(conn, board, request, config,
        status: status,
        log?: false,
        appeal_error: message
      )
    end
  end

  defp respond_deleted(conn, board, result, params) do
    config = conn.assigns.current_board_config

    redirect_path =
      if result.thread_deleted do
        "/#{board.uri}"
      else
        thread_redirect_or_board(board, result.thread_id, params, config)
      end

    if json_response?(conn, params) do
      json(conn, %{
        deleted_post_id: result.deleted_post_id,
        thread_id: result.thread_id,
        thread_deleted: result.thread_deleted,
        redirect: redirect_path
      })
    else
      redirect(conn, to: redirect_path)
    end
  end

  defp branch(params) do
    cond do
      Map.has_key?(params, "report_post_id") -> :report
      Map.has_key?(params, "delete_post_id") -> :delete
      legacy_action(params) == :report -> :report
      legacy_action(params) == :delete -> :delete
      Map.has_key?(params, "appeal_ban_id") or Map.has_key?(params, "ban_id") -> :appeal
      FeedbackSubmission.command?(params["body"]) -> :feedback
      true -> :post
    end
  end

  defp json_response?(conn, params \\ nil) do
    conn.assigns[:post_response_format] == :json or
      (is_map(params) and params["json_response"] == "1") or
      conn.params["json_response"] == "1"
  end

  defp normalize_legacy_params(conn, params) do
    params
    |> put_legacy_selected_checkbox_id()
    |> put_legacy_action_id()
    |> put_legacy_report_id()
    |> put_legacy_password(conn)
  end

  defp put_legacy_password(%{"password" => password} = params, _conn)
       when is_binary(password) and password != "",
       do: params

  defp put_legacy_password(params, conn) do
    case params["pwd"] do
      value when is_binary(value) and value != "" ->
        Map.put(params, "password", value)

      _ ->
        if branch(params) == :delete do
          params
        else
          case conn.req_cookies["password"] do
            value when is_binary(value) and value != "" -> Map.put(params, "password", value)
            _ -> params
          end
        end
    end
  end

  defp put_legacy_action_id(params) do
    legacy_id = legacy_selected_post_id(params)

    cond do
      is_nil(legacy_id) ->
        params

      legacy_action(params) == :delete and not Map.has_key?(params, "delete_post_id") ->
        Map.put(params, "delete_post_id", legacy_id)

      true ->
        params
    end
  end

  defp put_legacy_selected_checkbox_id(params) do
    case selected_checkbox_id(params) do
      nil -> params
      id -> Map.put_new(params, "delete[]", id)
    end
  end

  defp put_legacy_report_id(params) do
    legacy_id = legacy_selected_post_id(params)

    cond do
      is_nil(legacy_id) ->
        params

      legacy_action(params) == :report and not Map.has_key?(params, "report_post_id") ->
        Map.put(params, "report_post_id", legacy_id)

      true ->
        params
    end
  end

  defp legacy_action(params) do
    cond do
      Map.has_key?(params, "delete") ->
        :delete

      Map.has_key?(params, "report") ->
        :report

      true ->
        case params["mode"] do
          mode when is_binary(mode) ->
            case String.downcase(String.trim(mode)) do
              "delete" -> :delete
              "report" -> :report
              _ -> nil
            end

          _ ->
            nil
        end
    end
  end

  defp legacy_selected_post_id(params) do
    [
      Map.get(params, "delete_post_id"),
      Map.get(params, "report_post_id"),
      Map.get(params, "delete[]"),
      delete_key_id(params),
      report_key_id(params)
    ]
    |> Enum.find_value(&first_legacy_id/1)
  end

  defp delete_key_id(params) do
    Enum.find_value(params, fn
      {"delete_" <> id, _value} when id != "file" -> id
      _ -> nil
    end)
  end

  defp report_key_id(params) do
    Enum.find_value(params, fn
      {"report_" <> id, _value} -> id
      _ -> nil
    end)
  end

  defp first_legacy_id(nil), do: nil
  defp first_legacy_id(""), do: nil
  defp first_legacy_id(value) when is_binary(value), do: value
  defp first_legacy_id([value | _rest]), do: first_legacy_id(value)

  defp first_legacy_id(%{} = values),
    do: values |> Map.values() |> Enum.find_value(&first_legacy_id/1)

  defp first_legacy_id(_value), do: nil

  defp selected_checkbox_id(params) do
    Enum.find_value(params, fn
      {"delete_" <> id, value} ->
        if truthy_checkbox?(value), do: id, else: nil

      _ ->
        nil
    end)
  end

  defp truthy_checkbox?(value) when value in ["on", "1", 1, true], do: true
  defp truthy_checkbox?(_value), do: false

  defp delete_file_only?(params), do: truthy_checkbox?(params["file"])

  defp thread_redirect_or_board(board, nil, _params, _config), do: "/#{board.uri}"

  defp thread_redirect_or_board(board, thread_id, params, config) do
    if params["report_page"] == "board" do
      "/#{board.uri}"
    else
      case Posts.get_thread(board, thread_id) do
        {:ok, [thread | _]} -> ThreadPaths.thread_path(board, thread, config)
        {:error, :not_found} -> "/#{board.uri}/res/#{thread_id}.html"
      end
    end
  end

  defp public_thread_id(board, internal_thread_id) do
    case Posts.get_post_by_internal_id(board, internal_thread_id) do
      {:ok, thread} -> PublicIds.public_id(thread)
      _ -> internal_thread_id
    end
  end

  defp current_thread_page_state(board, internal_thread_id, config) do
    public_id = public_thread_id(board, internal_thread_id)

    page_num =
      case Posts.find_thread_page(board, public_id, config: config) do
        {:ok, value} -> value
        {:error, :not_found} -> 1
      end

    {page_num, ThreadPaths.board_page_path(board, page_num, config)}
  end

  defp error_status(:thread_not_found), do: :not_found
  defp error_status(:post_not_found), do: :not_found
  defp error_status(:stale_media), do: :conflict
  defp error_status(:ban_not_found), do: :not_found
  defp error_status(:ipaccess), do: :forbidden
  defp error_status(:ipaccess_imagelim), do: :forbidden
  defp error_status(:ipaccess_time), do: :forbidden
  defp error_status(:dnsbl), do: :forbidden
  defp error_status(:invalid_password), do: :forbidden
  defp error_status(:post_too_old), do: :unprocessable_entity
  defp error_status(:banned), do: :forbidden
  defp error_status(:thread_locked), do: :forbidden
  defp error_status(:invalid_referer), do: :forbidden
  defp error_status(:antispam), do: :unprocessable_entity
  defp error_status(:too_many_deletions), do: :too_many_requests
  defp error_status(:poll_rate_limited), do: :too_many_requests

  defp error_status(reason)
       when reason in [:invalid_poll, :multiple_polls, :poll_identity_required],
       do: :unprocessable_entity

  defp error_status(:too_many_threads), do: :unprocessable_entity
  defp error_status(:toomanylinks), do: :unprocessable_entity
  defp error_status(:toomanycites), do: :unprocessable_entity
  defp error_status(:toomanycross), do: :unprocessable_entity
  defp error_status(:invalid_captcha), do: :unprocessable_entity
  defp error_status(:invalid_embed), do: :unprocessable_entity
  defp error_status(:invalid_post_mode), do: :forbidden
  defp error_status(:board_locked), do: :forbidden
  defp error_status(:body_too_long), do: :unprocessable_entity

  defp error_status(reason)
       when reason in [
              :name_too_long,
              :email_too_long,
              :subject_too_long,
              :embed_too_long,
              :password_too_long
            ],
       do: :unprocessable_entity

  defp error_status(:too_many_lines), do: :unprocessable_entity
  defp error_status(:invalid_user_flag), do: :unprocessable_entity
  defp error_status(:reply_hard_limit), do: :unprocessable_entity
  defp error_status(:image_hard_limit), do: :unprocessable_entity
  defp error_status(:invalid_image), do: :unprocessable_entity
  defp error_status(:image_too_large), do: :unprocessable_entity
  defp error_status(:duplicate_post), do: :unprocessable_entity
  defp error_status(:duplicate_thread), do: :unprocessable_entity
  defp error_status(:duplicate_file), do: :unprocessable_entity
  defp error_status(:sample_filename), do: :unprocessable_entity
  defp error_status(:body_required), do: :unprocessable_entity
  defp error_status(:file_required), do: :unprocessable_entity
  defp error_status(:invalid_video), do: :unprocessable_entity
  defp error_status(:invalid_file_type), do: :unprocessable_entity
  defp error_status(:mime_exploit), do: :unprocessable_entity
  defp error_status(:file_too_large), do: :unprocessable_entity
  defp error_status(:access_list), do: :forbidden
  defp error_status(:upload_failed), do: :internal_server_error
  defp error_status(:media_busy), do: :service_unavailable
  defp error_status(:changeset), do: :unprocessable_entity

  defp error_message(:thread_not_found, _config), do: "Thread not found"

  defp error_message(:poll_rate_limited, config),
    do:
      "Poll creation is limited to #{Map.get(config, :max_polls_per_hour, 2)} per hour. Please try again later."

  defp error_message(:invalid_poll, _config),
    do:
      "Use /poll followed by a question (up to 300 characters) and 2–6 distinct options (up to 200 characters each). Put text containing spaces in double quotes."

  defp error_message(:multiple_polls, _config), do: "Only one poll is allowed per post."

  defp error_message(:poll_identity_required, _config),
    do: "A client address is required to create a poll."

  defp error_message(:post_not_found, _config), do: "Post not found"

  defp error_message(:ipaccess, config) do
    path = IpAccessAuth.auth_path(Map.get(config, :ip_access_auth, %{}))
    "Access denied; visit <a href=\"#{path}\">#{path}</a>"
  end

  defp error_message(:ipaccess_imagelim, config),
    do:
      "You were authenticated too recently; wait #{Map.get(config, :ipaccess_imagelim, 0)} hour(s)"

  defp error_message(:ipaccess_time, config),
    do:
      "You've been authenticated for under #{Map.get(config, :ipaccess_time, 0)} hours; image uploads disabled."

  defp error_message(:dnsbl, config), do: String.replace(config.error.dnsbl, "%s", "DNSBL")
  defp error_message(:invalid_password, config), do: config.error.password

  defp error_message(:post_too_old, config) do
    minutes = Map.get(config, :delete_post_max_age_minutes, 3)
    "You can't delete a post this old! (#{minutes} minutes)"
  end

  defp error_message(:banned, config), do: config.error.banned
  defp error_message(:thread_locked, config), do: config.error.locked
  defp error_message(:invalid_referer, config), do: config.error.referer
  defp error_message(:antispam, config), do: config.error.antispam

  defp error_message(:too_many_deletions, _config),
    do: "You've deleted too many posts this hour."

  defp error_message(:too_many_threads, config), do: config.error.too_many_threads
  defp error_message(:toomanylinks, config), do: config.error.toomanylinks
  defp error_message(:toomanycites, config), do: config.error.toomanycites
  defp error_message(:toomanycross, config), do: config.error.toomanycross
  defp error_message(:invalid_captcha, config), do: config.error.captcha
  defp error_message(:invalid_embed, config), do: config.error.invalid_embed
  defp error_message(:invalid_post_mode, config), do: config.error.bot
  defp error_message(:board_locked, config), do: config.error.board_locked
  defp error_message(:body_too_long, config), do: config.error.toolong_body

  defp error_message(:name_too_long, config),
    do: "Name is limited to #{config.max_name_length} characters."

  defp error_message(:email_too_long, config),
    do: "Email is limited to #{config.max_email_length} characters."

  defp error_message(:subject_too_long, config),
    do: "Subject is limited to #{config.max_subject_length} characters."

  defp error_message(:embed_too_long, config),
    do: "Embed URL is limited to #{config.max_embed_length} characters."

  defp error_message(:password_too_long, config),
    do: "Password is limited to #{config.post_password_max_length} characters."

  defp error_message(:too_many_lines, config), do: config.error.toomanylines
  defp error_message(:invalid_user_flag, config), do: config.error.invalid_flag
  defp error_message(:reply_hard_limit, config), do: config.error.reply_hard_limit
  defp error_message(:image_hard_limit, config), do: config.error.image_hard_limit
  defp error_message(:invalid_image, config), do: config.error.invalid_image
  defp error_message(:image_too_large, config), do: config.error.image_too_large
  defp error_message(:duplicate_post, config), do: config.error.duplicate_post
  defp error_message(:duplicate_thread, config), do: config.error.duplicate_thread
  defp error_message(:duplicate_file, config), do: config.error.duplicate_file
  defp error_message(:sample_filename, config), do: config.error.sample_filename
  defp error_message(:body_required, config), do: config.error.tooshort_body

  defp error_message(:file_required, config) do
    if config.force_image_op and config.allow_sticker_op do
      "File or sticker required."
    else
      config.error.file_required
    end
  end

  defp error_message(:invalid_video, _config),
    do: "Video could not be read or does not meet the codec, audio or duration requirements."

  defp error_message(:invalid_file_type, config), do: config.error.filetype
  defp error_message(:mime_exploit, config), do: config.error.mime_exploit
  defp error_message(:file_too_large, config), do: config.error.file_too_large
  defp error_message(:access_list, _config), do: "IP not permitted for multi-file OP posting."
  defp error_message(:upload_failed, config), do: config.error.upload_failed

  defp error_message(:stale_media, _config),
    do: "Media changed or is being updated. Refresh the page and try again."

  defp error_message(:media_busy, _config),
    do: "Media processing is busy. Please try again shortly."

  defp error_message(:ban_not_found, _config), do: "Ban not found"
  defp error_message(:changeset, _config), do: "Request invalid"

  defp appeal_error_message(:not_found), do: "That ban doesn't exist or is not for you."
  defp appeal_error_message(:appeals_disabled), do: "Ban appeals are disabled."
  defp appeal_error_message(:appeal_too_short), do: "You cannot appeal a ban of this length."

  defp appeal_error_message(:appeal_pending),
    do: "There is already a pending appeal for this ban."

  defp appeal_error_message(:appeal_limit), do: "You cannot appeal this ban again."

  defp appeal_error_status(:not_found), do: :not_found
  defp appeal_error_status(_reason), do: :forbidden

  defp error_message(changeset) do
    Enum.map_join(changeset.errors, ", ", fn {field, {message, _opts}} ->
      "#{field} #{message}"
    end)
  end

  defp maybe_put_captcha_refresh(payload, :invalid_captcha, config) do
    captcha = config.captcha || %{}

    if captcha.refresh_on_error do
      Map.merge(payload, %{
        refresh_captcha: true,
        captcha_provider: captcha.provider,
        captcha_field: captcha_field(captcha.provider),
        captcha_challenge: captcha.challenge,
        captcha_refresh_token: Integer.to_string(System.unique_integer([:positive]))
      })
    else
      payload
    end
  end

  defp maybe_put_captcha_refresh(payload, _reason, _config), do: payload

  defp captcha_field("native"), do: "captcha"
  defp captcha_field("recaptcha"), do: "g-recaptcha-response"
  defp captcha_field("hcaptcha"), do: "h-captcha-response"
  defp captcha_field(_provider), do: "captcha"

  defp put_post_success_cookie(conn, board, draft_key) do
    referer =
      conn
      |> get_req_header("referer")
      |> List.first()
      |> normalize_post_success_url()

    if is_binary(referer) and referer != "" do
      payload = %{
        "draft" => "eirinchan:draft:#{board.uri}:#{draft_key}",
        "url" => referer
      }

      cookie_name =
        payload
        |> Jason.encode!()
        |> then(&:crypto.hash(:sha256, &1))
        |> Base.encode16(case: :lower)
        |> binary_part(0, 16)
        |> then(&("eirinchan_posted_" <> &1))

      put_resp_cookie(
        conn,
        cookie_name,
        Jason.encode!(payload),
        CookiePolicy.transient(120)
      )
    else
      conn
    end
  end

  defp normalize_post_success_url(nil), do: nil

  defp normalize_post_success_url(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} = uri when is_binary(scheme) and is_binary(host) ->
        path =
          uri.path
          |> case do
            nil -> "/"
            "" -> "/"
            value -> value
          end
          |> case do
            "/" = value -> value
            value -> String.replace_trailing(value, "/", "")
          end

        port =
          case {uri.port, scheme} do
            {80, "http"} -> nil
            {443, "https"} -> nil
            {value, _} -> value
          end

        %{uri | path: path, fragment: nil, port: port}
        |> URI.to_string()

      _ ->
        url
        |> String.split("#", parts: 2)
        |> hd()
    end
  end

  defp log_post_error(reason, status, conn) do
    level =
      if status in [:internal_server_error] do
        :error
      else
        :warning
      end

    metadata =
      Map.merge(
        %{
          reason: reason,
          status: Plug.Conn.Status.code(status),
          board: conn.assigns.current_board.uri,
          request_id: Logger.metadata()[:request_id]
        },
        conn.assigns[:post_failure_metadata] || %{}
      )

    log_post_failure_details(conn, metadata, level)
  end

  defp log_post_failure_details(conn, metadata, level) do
    invalid_image_diagnostics = build_invalid_image_diagnostics(conn.params, metadata)

    payload =
      %{
        board: conn.assigns.current_board.uri,
        status: metadata.status,
        reason: metadata.reason,
        method: conn.method,
        request_path: conn.request_path,
        content_type: List.first(get_req_header(conn, "content-type")),
        content_length: List.first(get_req_header(conn, "content-length")),
        branch: branch(conn.params),
        moderator: failure_moderator_metadata(conn.assigns[:current_moderator]),
        browser_identity_present: is_binary(conn.assigns[:browser_ref]),
        uploads: failure_upload_context(conn.params)
      }
      |> Map.merge(Map.drop(metadata, [:reason, :status, :board]))
      |> maybe_put_invalid_image_diagnostics(invalid_image_diagnostics)

    EventLog.log(conn, "post.rejected", payload, level)

    :ok
  end

  defp maybe_put_invalid_image_diagnostics(payload, diagnostics) when is_list(diagnostics) do
    Map.put(payload, :invalid_image_diagnostics, diagnostics)
  end

  defp maybe_put_invalid_image_diagnostics(payload, _diagnostics), do: payload

  defp failure_moderator_metadata(nil), do: nil

  defp failure_moderator_metadata(moderator) do
    %{
      id: moderator.id,
      role: moderator.role
    }
  end

  defp failure_upload_context(params) do
    params
    |> upload_params()
    |> Enum.map(&failure_upload_metadata/1)
  end

  defp upload_params(params) do
    [
      Map.get(params, "file"),
      Map.get(params, "files"),
      Map.get(params, "files[]")
    ]
    |> List.flatten()
    |> Enum.filter(&match?(%Plug.Upload{}, &1))
  end

  defp failure_upload_metadata(%Plug.Upload{} = upload) do
    stat =
      case File.stat(upload.path) do
        {:ok, file_stat} -> file_stat
        _ -> nil
      end

    %{
      format: upload_format(upload),
      size: stat && stat.size
    }
  end

  defp build_invalid_image_diagnostics(_params, %{reason: reason}) when reason != :invalid_image,
    do: nil

  defp build_invalid_image_diagnostics(params, %{request_id: request_id}) do
    params
    |> collect_uploaded_files()
    |> Enum.with_index(1)
    |> Enum.map(fn {{field_path, upload}, index} ->
      describe_invalid_image_upload(field_path, upload, request_id, index)
    end)
  end

  defp collect_uploaded_files(value), do: collect_uploaded_files(value, [])

  defp collect_uploaded_files(%Plug.Upload{} = upload, path),
    do: [{Enum.join(path, "."), upload}]

  defp collect_uploaded_files(value, path) when is_map(value) do
    Enum.flat_map(value, fn {key, nested} ->
      collect_uploaded_files(nested, path ++ [to_string(key)])
    end)
  end

  defp collect_uploaded_files(value, path) when is_list(value) do
    value
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {nested, index} ->
      collect_uploaded_files(nested, path ++ [Integer.to_string(index)])
    end)
  end

  defp collect_uploaded_files(_value, _path), do: []

  defp upload_format(upload) do
    ext = upload.filename |> Path.extname() |> String.downcase()

    if Eirinchan.Uploads.image_extension?(ext) or Eirinchan.Uploads.video_extension?(ext),
      do: ext,
      else: "other"
  end

  defp describe_invalid_image_upload(_field_path, upload, request_id, index) do
    # Keep the decoder status, never its output (which can contain private paths).
    status =
      case Command.run("identify", ["-ping", "-format", "%m", upload.path <> "[0]"],
             stderr_to_stdout: true
           ) do
        {_, status} -> status
      end

    %{
      index: index,
      format: upload_format(upload),
      decoder_status: status,
      quarantined: is_binary(quarantine_invalid_upload(upload, request_id, index))
    }
  rescue
    _ -> %{index: index, decoder_status: :unavailable}
  end

  defp quarantine_invalid_upload(%Plug.Upload{} = upload, request_id, index) do
    if Application.get_env(:eirinchan, :quarantine_invalid_uploads, false) do
      do_quarantine_invalid_upload(upload, request_id, index)
    end
  end

  defp do_quarantine_invalid_upload(upload, request_id, index) do
    destination_dir = Application.fetch_env!(:eirinchan, :quarantine_invalid_upload_root)
    File.mkdir_p!(destination_dir)

    extension = Path.extname(upload.filename)
    basename = upload.filename |> Path.basename(extension) |> sanitize_filename_component()
    request_component = sanitize_filename_component(request_id || "no-request-id")

    destination =
      Path.join(destination_dir, "#{request_component}-#{index}-#{basename}#{extension}")

    case File.cp(upload.path, destination) do
      :ok -> Path.basename(destination)
      {:error, _reason} -> nil
    end
  rescue
    _error ->
      nil
  end

  defp sanitize_filename_component(value) when is_binary(value) do
    value
    |> String.replace(~r/[^A-Za-z0-9._-]+/u, "_")
    |> String.trim("_")
    |> case do
      "" -> "upload"
      sanitized -> sanitized
    end
  end
end
