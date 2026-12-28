defmodule EirinchanWeb.PostErrors do
  @moduledoc "Public rejection contract shared by preflight and submission."
  alias Eirinchan.IpAccessAuth

  @alerts %{
    ipaccess: "Authentication is required before this post can be submitted.",
    body_required: "This post requires a non-empty comment.",
    duplicate_post: "A post with the same content was already submitted recently.",
    duplicate_file: "This attachment is a duplicate of an existing file.",
    invalid_image: "The image could not be decoded or has an unsupported format.",
    mime_exploit: "The attachment failed the file content safety check.",
    invalid_file_type: "This board does not accept the attachment type or its contents do not match its extension.",
    invalid_user_flag: "One or more flag codes are invalid for this board.",
    upload_failed: "The server could not process or store the attachment. The post was not created.",
    media_busy: "The server is currently processing too many attachments.",
    sample_filename: "An attachment filename contains sample or p0_master. This board requires the original file."
  }

  def payload(reason, message) do
    base = %{error_code: Atom.to_string(reason), error: message}
    if alert = @alerts[reason], do: Map.put(base, :alert, alert), else: base
  end

  def error_status(:thread_not_found), do: :not_found
  def error_status(:post_not_found), do: :not_found
  def error_status(:stale_media), do: :conflict
  def error_status(:ban_not_found), do: :not_found
  def error_status(:ipaccess), do: :forbidden
  def error_status(:ipaccess_imagelim), do: :forbidden
  def error_status(:ipaccess_time), do: :forbidden
  def error_status(:dnsbl), do: :forbidden
  def error_status(:invalid_password), do: :forbidden
  def error_status(:post_too_old), do: :unprocessable_entity
  def error_status(:banned), do: :forbidden
  def error_status(:thread_locked), do: :forbidden
  def error_status(:invalid_referer), do: :forbidden
  def error_status(:antispam), do: :unprocessable_entity
  def error_status(:too_many_deletions), do: :too_many_requests
  def error_status(:poll_rate_limited), do: :too_many_requests

  def error_status(reason)
       when reason in [:invalid_poll, :multiple_polls, :poll_identity_required],
       do: :unprocessable_entity

  def error_status(:too_many_threads), do: :unprocessable_entity
  def error_status(:toomanylinks), do: :unprocessable_entity
  def error_status(:toomanycites), do: :unprocessable_entity
  def error_status(:toomanycross), do: :unprocessable_entity
  def error_status(:invalid_captcha), do: :unprocessable_entity
  def error_status(:invalid_embed), do: :unprocessable_entity
  def error_status(:invalid_post_fields), do: :unprocessable_entity
  def error_status(:invalid_post_mode), do: :forbidden
  def error_status(:board_locked), do: :forbidden
  def error_status(:body_too_long), do: :unprocessable_entity

  def error_status(reason)
       when reason in [
              :name_too_long,
              :email_too_long,
              :subject_too_long,
              :embed_too_long,
              :password_too_long
            ],
       do: :unprocessable_entity

  def error_status(:too_many_lines), do: :unprocessable_entity
  def error_status(:invalid_user_flag), do: :unprocessable_entity
  def error_status(:reply_hard_limit), do: :unprocessable_entity
  def error_status(:image_hard_limit), do: :unprocessable_entity
  def error_status(:invalid_image), do: :unprocessable_entity
  def error_status(:image_too_large), do: :unprocessable_entity
  def error_status(:duplicate_post), do: :unprocessable_entity
  def error_status(:duplicate_thread), do: :unprocessable_entity
  def error_status(:duplicate_file), do: :unprocessable_entity
  def error_status(:sample_filename), do: :unprocessable_entity
  def error_status(:body_required), do: :unprocessable_entity
  def error_status(:file_required), do: :unprocessable_entity
  def error_status(:invalid_video), do: :unprocessable_entity
  def error_status(:invalid_file_type), do: :unprocessable_entity
  def error_status(:mime_exploit), do: :unprocessable_entity
  def error_status(:file_too_large), do: :unprocessable_entity
  def error_status(:access_list), do: :forbidden
  def error_status(:upload_failed), do: :internal_server_error
  def error_status(:media_busy), do: :service_unavailable
  def error_status(:changeset), do: :unprocessable_entity

  def error_message(:thread_not_found, _config), do: "Thread not found"

  def error_message(:poll_rate_limited, config),
    do:
      "Poll creation is limited to #{Map.get(config, :max_polls_per_hour, 2)} per hour. Please try again later."

  def error_message(:invalid_poll, _config),
    do:
      "Use /poll followed by a question (up to 300 characters) and 2–6 distinct options (up to 200 characters each). Put text containing spaces in double quotes."

  def error_message(:multiple_polls, _config), do: "Only one poll is allowed per post."

  def error_message(:poll_identity_required, _config),
    do: "A client address is required to create a poll."

  def error_message(:post_not_found, _config), do: "Post not found"

  def error_message(:ipaccess, config) do
    path = IpAccessAuth.auth_path(Map.get(config, :ip_access_auth, %{}))
    "Access denied; visit <a href=\"#{path}\">#{path}</a>"
  end

  def error_message(:ipaccess_imagelim, config),
    do:
      "You were authenticated too recently; wait #{Map.get(config, :ipaccess_imagelim, 0)} hour(s)"

  def error_message(:ipaccess_time, config),
    do:
      "You've been authenticated for under #{Map.get(config, :ipaccess_time, 0)} hours; image uploads disabled."

  def error_message(:dnsbl, config), do: String.replace(config.error.dnsbl, "%s", "DNSBL")
  def error_message(:invalid_password, config), do: config.error.password

  def error_message(:post_too_old, config) do
    minutes = Map.get(config, :delete_post_max_age_minutes, 3)
    "You can't delete a post this old! (#{minutes} minutes)"
  end

  def error_message(:banned, config), do: config.error.banned
  def error_message(:thread_locked, config), do: config.error.locked
  def error_message(:invalid_referer, config), do: config.error.referer
  def error_message(:antispam, config), do: config.error.antispam

  def error_message(:too_many_deletions, _config),
    do: "You've deleted too many posts this hour."

  def error_message(:too_many_threads, config), do: config.error.too_many_threads
  def error_message(:toomanylinks, config), do: config.error.toomanylinks
  def error_message(:toomanycites, config), do: config.error.toomanycites
  def error_message(:toomanycross, config), do: config.error.toomanycross
  def error_message(:invalid_captcha, config), do: config.error.captcha
  def error_message(:invalid_embed, config), do: config.error.invalid_embed
  def error_message(:invalid_post_fields, _config), do: "A text field has an invalid format."
  def error_message(:invalid_post_mode, config), do: config.error.bot
  def error_message(:board_locked, config), do: config.error.board_locked
  def error_message(:body_too_long, config), do: config.error.toolong_body

  def error_message(:name_too_long, config),
    do: "Name is limited to #{config.max_name_length} characters."

  def error_message(:email_too_long, config),
    do: "Email is limited to #{config.max_email_length} characters."

  def error_message(:subject_too_long, config),
    do: "Subject is limited to #{config.max_subject_length} characters."

  def error_message(:embed_too_long, config),
    do: "Embed URL is limited to #{config.max_embed_length} characters."

  def error_message(:password_too_long, config),
    do: "Password is limited to #{config.post_password_max_length} characters."

  def error_message(:too_many_lines, config), do: config.error.toomanylines
  def error_message(:invalid_user_flag, config), do: config.error.invalid_flag
  def error_message(:reply_hard_limit, config), do: config.error.reply_hard_limit
  def error_message(:image_hard_limit, config), do: config.error.image_hard_limit
  def error_message(:invalid_image, config), do: config.error.invalid_image
  def error_message(:image_too_large, config), do: config.error.image_too_large
  def error_message(:duplicate_post, config), do: config.error.duplicate_post
  def error_message(:duplicate_thread, config), do: config.error.duplicate_thread
  def error_message(:duplicate_file, config), do: config.error.duplicate_file
  def error_message(:sample_filename, config), do: config.error.sample_filename
  def error_message(:body_required, config), do: config.error.tooshort_body

  def error_message(:file_required, config) do
    if config.force_image_op and config.allow_sticker_op do
      "File or sticker required."
    else
      config.error.file_required
    end
  end

  def error_message(:invalid_video, _config),
    do: "Video could not be read or does not meet the codec, audio or duration requirements."

  def error_message(:invalid_file_type, config), do: config.error.filetype
  def error_message(:mime_exploit, config), do: config.error.mime_exploit
  def error_message(:file_too_large, config), do: config.error.file_too_large
  def error_message(:access_list, _config), do: "IP not permitted for multi-file OP posting."
  def error_message(:upload_failed, config), do: config.error.upload_failed

  def error_message(:stale_media, _config),
    do: "Media changed or is being updated. Refresh the page and try again."

  def error_message(:media_busy, _config),
    do: "Media processing is busy. Please try again shortly."

  def error_message(:ban_not_found, _config), do: "Ban not found"
  def error_message(:changeset, _config), do: "Request invalid"
end
