defmodule Eirinchan.Posts.RequestGuards do
  @moduledoc false

  alias Eirinchan.AccessList
  alias Eirinchan.Bans
  alias Eirinchan.BrowserAbuse
  alias Eirinchan.Captcha
  alias Eirinchan.DNSBL
  alias Eirinchan.Moderation
  alias Eirinchan.Moderation.ModUser
  alias Eirinchan.Posts.Post
  alias Eirinchan.Repo
  alias Eirinchan.Uploads

  def validate_post_button(true, attrs, config) do
    if valid_post_button?(attrs["post"], config.button_newtopic, ["New Topic", "New Thread"]) do
      :ok
    else
      {:error, :invalid_post_mode}
    end
  end

  def validate_post_button(false, attrs, config) do
    if valid_post_button?(attrs["post"], config.button_reply, ["New Reply", "Reply"]) do
      :ok
    else
      {:error, :invalid_post_mode}
    end
  end

  def validate_referer(_request, %{referer_match: false}, _board), do: :ok

  def validate_referer(request, config, board) do
    if moderator_board_access?(request, board) do
      :ok
    else
      referer = request[:referer] || request["referer"]

      if is_binary(referer) and Regex.match?(config.referer_match, URI.decode(referer)) do
        :ok
      else
        {:error, :invalid_referer}
      end
    end
  end

  def validate_ipaccess(attrs, request, config, board) do
    cond do
      moderator_board_access?(request, board) ->
        :ok

      not Map.get(config, :ipaccess, false) ->
        :ok

      ipaccess_reply_bypass?(attrs, config) ->
        :ok

      ip_nulling_flag_bypass?(attrs, config) ->
        :ok

      AccessList.authorized?(request) ->
        :ok

      true ->
        {:error, :ipaccess}
    end
  end

  # Media metadata is unavailable during preflight, so enforce the image-age
  # restriction separately after the base allow/deny decision has succeeded.
  def validate_ipaccess_upload(attrs, request, config, board) do
    cond do
      moderator_board_access?(request, board) -> :ok
      not Map.get(config, :ipaccess, false) -> :ok
      ipaccess_reply_bypass?(attrs, config) -> :ok
      ip_nulling_flag_bypass?(attrs, config) -> :ok
      true -> validate_ipaccess_imagelim(attrs, request, config)
    end
  end

  def validate_ipaccess_time(attrs, request, config, opts \\ []) do
    hours = Map.get(config, :ipaccess_time, 0)

    if is_integer(hours) and hours > 0 and not ip_nulling_flag_bypass?(attrs, config) and
         image_attempt?(attrs) do
      repo = Keyword.get(opts, :repo, Repo)

      seconds =
        if Keyword.has_key?(opts, :grant),
          do: AccessList.grant_age_seconds(Keyword.get(opts, :grant), repo),
          else: AccessList.request_age(request, repo)

      if is_integer(seconds) and seconds >= hours * 3600, do: :ok, else: {:error, :ipaccess_time}
    else
      :ok
    end
  end

  defp image_attempt?(attrs) do
    uploaded_image?(attrs) or
      Enum.any?(Eirinchan.Posts.UploadPreparation.uploads(attrs), fn upload ->
        String.starts_with?(upload.content_type || "", "image/") or
          String.downcase(Path.extname(upload.filename || "")) in ~w(.png .jpg .jpeg .gif .webp .bmp .avif .heic .heif)
      end)
  end

  def validate_dnsbl(attrs, request, config) do
    cond do
      not Map.get(config, :use_dnsbl, true) ->
        :ok

      ipaccess_reply_bypass?(attrs, config) ->
        :ok

      ip_nulling_flag_bypass?(attrs, config) ->
        :ok

      true ->
        dnsbl_opts =
          case Map.get(request, :dnsbl_resolver) do
            resolver when is_function(resolver, 1) -> [resolver: resolver]
            _ -> []
          end

        case DNSBL.check(Map.get(request, :remote_ip), config, dnsbl_opts) do
          :ok -> :ok
          {:error, _name} -> {:error, :dnsbl}
        end
    end
  end

  def validate_board_lock(config, request, board) do
    if config.board_locked and not moderator_board_access?(request, board) do
      {:error, :board_locked}
    else
      :ok
    end
  end

  def validate_thread_lock(nil, _request, _board), do: :ok

  def validate_thread_lock(%Post{locked: true}, request, board) do
    if moderator_board_access?(request, board), do: :ok, else: {:error, :thread_locked}
  end

  def validate_thread_lock(%Post{}, _request, _board), do: :ok

  def validate_hidden_input(attrs, config, request, board) do
    if moderator_board_access?(request, board) do
      :ok
    else
      hidden_name = to_string(config.hidden_input_name || "hash")

      cond do
        is_nil(config.hidden_input_hash) ->
          :ok

        Map.get(attrs, hidden_name) == config.hidden_input_hash ->
          :ok

        true ->
          {:error, :antispam}
      end
    end
  end

  def validate_antispam_question(false, _attrs, _config, _request, _board), do: :ok

  def validate_antispam_question(true, attrs, config, request, board) do
    if moderator_board_access?(request, board) or not is_binary(config.antispam_question) do
      :ok
    else
      answer =
        (attrs["antispam_answer"] || attrs["simple_spam"])
        |> to_string()
        |> String.trim()
        |> String.downcase()

      expected =
        config.antispam_question_answer
        |> to_string()
        |> String.trim()
        |> String.downcase()

      cond do
        answer != "" and answer == expected ->
          :ok

        is_binary(config.error.simple_spam) ->
          {:error, {:filter_rejected, config.error.simple_spam}}

        true ->
          {:error, :antispam}
      end
    end
  end

  def validate_captcha(attrs, config, request, board, op?, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    if moderator_board_access?(request, board) or
         not captcha_required_for_request?(config, op?, request, repo: repo) do
      :ok
    else
      Captcha.verify(config, attrs, request)
    end
  end

  def validate_ban(_attrs, request, board, config) do
    if moderator_board_access?(request, board) do
      :ok
    else
      ip = request[:remote_ip] || request["remote_ip"]
      opts = Eirinchan.BanCookie.match_options(request)

      case Bans.active_bans_for_request(board, ip, opts) do
        [] ->
          if Enum.any?(proxy_ips(config, request), &Bans.active_ban_for_request(board, &1, opts)),
            do: {:error, :banned},
            else: :ok

        bans ->
          Bans.Evasion.record(ip, opts, bans)
          {:error, :banned}
      end
    end
  end

  defp proxy_ips(%{proxy_check: true}, request) do
    for candidate <-
          String.split(request[:forwarded_for] || request["forwarded_for"] || "", ",", parts: 17)
          |> Enum.take(16),
        {:ok, ip} <- [Eirinchan.IpMatching.parse_ip(candidate)],
        do: ip
  end

  defp proxy_ips(_, _), do: []

  def captcha_required?(config, op?) do
    captcha = Map.get(config, :captcha, %{})

    cond do
      not Map.get(captcha, :enabled, false) -> false
      Map.get(captcha, :mode) == "none" -> false
      Map.get(captcha, :mode) == "op" -> op?
      Map.get(captcha, :mode) == "reply" -> not op?
      true -> true
    end
  end

  def captcha_required_for_request?(config, op?, request, opts \\ []) do
    (captcha_required?(config, op?) and Captcha.applies?(config.captcha, request)) or
      BrowserAbuse.challenge_required?(request, config, opts)
  end

  defp valid_post_button?(value, configured, aliases) when is_binary(value) do
    normalized =
      value
      |> String.trim()
      |> String.downcase()

    accepted =
      [configured | aliases]
      |> Enum.filter(&is_binary/1)
      |> Enum.map(&(String.trim(&1) |> String.downcase()))

    normalized in accepted
  end

  defp valid_post_button?(_value, _configured, _aliases), do: false

  defp request_moderator(request), do: request[:moderator] || request["moderator"]

  defp ip_nulling_flag_bypass?(attrs, config) do
    threshold = Map.get(config, :ip_nulling_flags, 0)

    Map.get(config, :user_flag, false) and
      is_integer(threshold) and threshold > 0 and
      submitted_flag_length(attrs) >= threshold
  end

  defp ipaccess_reply_bypass?(attrs, config) do
    Map.get(config, :ipaccess_replies, false) and reply?(attrs) and not uploaded_file?(attrs)
  end

  defp validate_ipaccess_imagelim(attrs, request, config) do
    hours = Map.get(config, :ipaccess_imagelim, 0)

    cond do
      not is_integer(hours) or hours <= 0 ->
        :ok

      not uploaded_image?(attrs) ->
        :ok

      true ->
        case AccessList.request_age(request, Repo) do
          age when is_integer(age) and age < hours * 3600 -> {:error, :ipaccess_imagelim}
          _ -> :ok
        end
    end
  end

  defp reply?(attrs) when is_map(attrs), do: present?(Map.get(attrs, "thread"))
  defp reply?(_attrs), do: false

  defp uploaded_file?(attrs) when is_map(attrs) do
    match?(%Plug.Upload{}, Map.get(attrs, "file")) or
      attrs
      |> Map.values()
      |> Enum.any?(fn
        %Plug.Upload{} ->
          true

        uploads when is_list(uploads) ->
          Enum.any?(uploads, &match?(%Plug.Upload{}, &1))

        uploads when is_map(uploads) ->
          uploads |> Map.values() |> Enum.any?(&match?(%Plug.Upload{}, &1))

        _ ->
          false
      end)
  end

  defp uploaded_image?(attrs) when is_map(attrs) do
    attrs
    |> Map.get("__upload_entries__", [])
    |> Enum.any?(fn %{metadata: metadata} -> Uploads.image?(metadata) end)
  end

  defp uploaded_image?(_attrs), do: false

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(nil), do: false
  defp present?(_value), do: true

  defp submitted_flag_length(attrs) when is_map(attrs) do
    attrs
    |> Map.get("user_flag", Map.get(attrs, "flags", ""))
    |> to_string()
    |> String.trim()
    |> String.length()
  end

  defp submitted_flag_length(_attrs), do: 0

  defp moderator_board_access?(request, board) do
    case request_moderator(request) do
      %ModUser{} = moderator -> Moderation.board_access?(moderator, board)
      _ -> false
    end
  end
end
