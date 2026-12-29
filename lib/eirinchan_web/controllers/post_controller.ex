defmodule EirinchanWeb.PostController do
  use EirinchanWeb, :controller

  import EirinchanWeb.PostErrors, only: [error_message: 2, error_status: 1]
  alias EirinchanWeb.{PostErrors, PostDiagnostics}

  alias Eirinchan.Antispam
  alias Eirinchan.Bans
  alias Eirinchan.Boards
  alias Eirinchan.EventLog
  alias Eirinchan.Feedback.Submission, as: FeedbackSubmission
  alias Eirinchan.ModerationLog
  alias Eirinchan.PostOwnership
  alias Eirinchan.Posts
  alias Eirinchan.Posts.PublicIds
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

    case Posts.UploadCheck.check(board, params, request, config) do
      :ok ->
        json(conn, %{allowed: true})

      {:error, reason} ->
        conn
        |> PostOutcomes.mark(:check, reason, true)
        |> put_status(error_status(reason))
        |> json(PostErrors.payload(reason, error_message(reason, config)))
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
        submit_post(conn, board, params, config, request)
    end
  end

  defp submit_post(conn, board, params, config, request) do
    upload? = Posts.UploadPreparation.has_upload?(params)

    case Posts.create_public_post(board, params, config: config, request: request) do
      {:ok, post, meta} ->
        conn
        |> PostOutcomes.mark(:post, :accepted, upload?)
        |> respond_created(board, post, params, meta)

      {:error, {:filter_rejected, message}} ->
        conn
        |> PostOutcomes.mark(:post, :antispam, upload?)
        |> respond_error(:antispam, error_status(:antispam), message, config)

      {:error, :banned} ->
        conn
        |> PostOutcomes.mark(:post, :banned, upload?)
        |> respond_banned(board, request, config)

      {:error, %Ecto.Changeset{} = changeset} ->
        conn
        |> PostOutcomes.mark(:post, :changeset, upload?)
        |> respond_changeset_error(changeset)

      {:error, reason} when is_atom(reason) ->
        conn
        |> PostOutcomes.mark(:post, reason, upload?)
        |> respond_error(reason, error_status(reason), error_message(reason, config), config)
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

    parent = if post.thread_id, do: Posts.get_post_by_internal_id(board, thread_id), else: {:ok, post}
    public_thread_id = case parent do
      {:ok, thread} -> PublicIds.public_id(thread)
      _ -> thread_id
    end

    config = conn.assigns.current_board_config
    _ = maybe_record_post_ownership(conn, post)
    watcher_metrics = maybe_watch_thread_on_reply(conn, board, post)
    draft_key = if post.thread_id, do: public_thread_id, else: "new"
    conn = put_post_success_cookie(conn, board, draft_key)
    op? = is_nil(post.thread_id)

    redirect_path =
      case parent do
        {:ok, thread} ->
          suffix = if op?, do: "", else: "#p#{PublicIds.public_id(post)}"
          ThreadPaths.thread_path(board, thread, config) <> suffix
        _ -> "/#{board.uri}"
      end

    if json_response?(conn, params) do
      {board_page_num, board_page_path} =
        if post.thread_id do
          current_thread_page_state(board, parent, config)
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
          case parent do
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

  defp respond_error(conn, reason, status, message, config) do
    PostDiagnostics.log(reason, status, conn, branch(conn.params))
    conn = if reason == :media_busy, do: put_resp_header(conn, "retry-after", "2"), else: conn

    conn =
      if reason in [:antispam, :too_many_deletions, :poll_rate_limited],
        do: Statistics.mark_rate_limited(conn, branch(conn.params)),
        else: conn

    if json_response?(conn) do
      payload =
        PostErrors.payload(reason, message)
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
    if Keyword.get(opts, :log?, true), do: PostDiagnostics.log(:banned, status, conn, branch(conn.params))

    context =
      Bans.appeal_context_for_request(
        board,
        request.remote_ip,
        config,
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

    context =
      Bans.appeal_context_for_request(
        board,
        request.remote_ip,
        config,
        Eirinchan.BanCookie.match_options(request)
      )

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

  defp current_thread_page_state(board, {:error, _}, _config), do: {1, "/#{board.uri}"}

  defp current_thread_page_state(board, {:ok, thread}, config) do
    page_num =
      case Posts.find_thread_page(board, thread, config: config) do
        {:ok, value} -> value
        {:error, :not_found} -> 1
      end

    {page_num, ThreadPaths.board_page_path(board, page_num, config)}
  end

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
end
