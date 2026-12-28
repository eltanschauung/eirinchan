defmodule Eirinchan.Posts.UploadCheck do
  @moduledoc """
  Advisory checks before the browser sends a file. Never reserve an attempt,
  consume a captcha, or allow this result to bypass submission checks.
  """
  alias Eirinchan.Posts.{RequestGuards, ThreadLookup, Validation}

  def check(board, params, request, config, repo \\ Eirinchan.Repo) do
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
         :ok <- RequestGuards.validate_ipaccess_time(attrs, request, config, repo: repo),
         :ok <- RequestGuards.validate_ipaccess_upload(attrs, request, config, board),
         :ok <- Validation.validate_multi_upload(params["multi_op"] == "true", request),
         {:ok, thread} <- ThreadLookup.fetch_thread(board, thread_id, repo),
         :ok <- RequestGuards.validate_thread_lock(thread, request, board),
         :ok <- Validation.validate_reply_limit(board, thread, config, repo),
         :ok <- Validation.validate_image_count(board, thread, image_count, config, repo) do
      :ok
    end
  end
end
