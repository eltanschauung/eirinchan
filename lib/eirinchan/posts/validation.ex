defmodule Eirinchan.Posts.Validation do
  @moduledoc false

  import Ecto.Query, only: [from: 2]

  alias Eirinchan.AccessList
  alias Eirinchan.Posts.Post
  alias Eirinchan.Posts.PostFile
  alias Eirinchan.Posts.UploadPreparation
  alias Eirinchan.Uploads
  alias Eirinchan.WhaleStickers

  def validate_body(op?, attrs, config) do
    require_body = if(op?, do: config.force_body_op, else: config.force_body)

    has_media =
      present_embed?(attrs) or
        UploadPreparation.has_upload?(attrs) or
        Map.get(attrs, "__upload_entries__", []) != []

    if (require_body or not has_media) and body_blank?(attrs["body"]) do
      {:error, :body_required}
    else
      :ok
    end
  end

  def validate_multi_upload(multi_op?, request) do
    if multi_op? and AccessList.enabled?() and
         not AccessList.authorized?(request),
       do: {:error, :access_list},
       else: :ok
  end

  def validate_upload_preflight(op?, attrs, config, request) do
    uploads = UploadPreparation.uploads(attrs)

    cond do
      uploads == [] and UploadPreparation.remote_upload_requested?(attrs) ->
        {:error, :upload_failed}

      uploads == [] and missing_required_file?(op?, attrs, config) ->
        {:error, :file_required}

      config.reject_sample_filenames and sample_filename?(uploads) ->
        {:error, :sample_filename}

      true ->
        with :ok <- validate_multi_upload(op? and length(uploads) > 1, request),
             :ok <- validate_raw_upload_types(uploads, config, op?),
             :ok <- validate_raw_upload_sizes(uploads, config) do
          :ok
        end
    end
  end

  def validate_body_limits(attrs, config) do
    body = attrs["body"] || ""

    cond do
      field_too_long?(attrs, "name", config.max_name_length) ->
        {:error, :name_too_long}

      field_too_long?(attrs, "email", config.max_email_length) ->
        {:error, :email_too_long}

      field_too_long?(attrs, "subject", config.max_subject_length) ->
        {:error, :subject_too_long}

      field_too_long?(attrs, "embed", config.max_embed_length) ->
        {:error, :embed_too_long}

      field_too_long?(attrs, "password", config.post_password_max_length) ->
        {:error, :password_too_long}

      is_integer(config.max_body) and config.max_body > 0 and
          String.length(body) > config.max_body ->
        {:error, :body_too_long}

      is_integer(config.maximum_lines) and config.maximum_lines > 0 and
          String.split(body, "\n") |> length() > config.maximum_lines ->
        {:error, :too_many_lines}

      true ->
        :ok
    end
  end

  defp field_too_long?(attrs, field, limit) when is_integer(limit) and limit > 0 do
    case Map.get(attrs, field) do
      value when is_binary(value) -> String.length(value) > limit
      _other -> false
    end
  end

  defp field_too_long?(_attrs, _field, _limit), do: false

  def validate_upload(op?, attrs, config, request) do
    entries = Map.get(attrs, "__upload_entries__", [])

    cond do
      entries == [] and missing_required_file?(op?, attrs, config) ->
        {:error, :file_required}

      entries == [] ->
        :ok

      true ->
        with :ok <- validate_multi_upload(op? and length(entries) > 1, request),
             :ok <- validate_entries(entries, config, op?) do
          validate_total_upload_size(entries, config)
        end
    end
  end

  defp missing_required_file?(op?, attrs, config) do
    op? and config.force_image_op and not present_embed?(attrs) and
      not (config.allow_sticker_op and WhaleStickers.contains_sticker?(attrs["body"], config))
  end

  defp validate_entries(entries, config, op?) do
    Enum.reduce_while(entries, :ok, fn entry, :ok ->
      case validate_upload_entry(entry.upload, entry.metadata, config, op?) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def validate_image_dimensions(attrs, _config)
      when not is_map_key(attrs, "__upload_entries__"),
      do: :ok

  def validate_image_dimensions(attrs, config) do
    attrs
    |> Map.get("__upload_entries__", [])
    |> Enum.reduce_while(:ok, fn %{metadata: metadata}, :ok ->
      case validate_image_entry_dimensions(metadata, config) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  def validate_reply_limit(_board, nil, _config, _repo), do: :ok

  def validate_reply_limit(board, thread, config, repo) do
    if config.reply_hard_limit in [0, nil] do
      :ok
    else
      replies = cached_reply_count(thread) || live_reply_count(board, thread, repo)

      if replies >= config.reply_hard_limit, do: {:error, :reply_hard_limit}, else: :ok
    end
  end

  def validate_image_limit(board, thread, attrs, config, repo) do
    additional_images =
      attrs
      |> Map.get("__upload_entries__", [])
      |> Enum.count(fn %{metadata: metadata} -> Uploads.image?(metadata) end)

    validate_image_count(board, thread, additional_images, config, repo)
  end

  def validate_image_count(_board, nil, _count, _config, _repo), do: :ok
  def validate_image_count(_board, _thread, 0, _config, _repo), do: :ok

  def validate_image_count(board, thread, count, config, repo) do
    if config.image_hard_limit in [0, nil] do
      :ok
    else
      current_images = cached_image_count(thread) || live_image_count(board, thread, repo)

      if current_images + count > config.image_hard_limit,
        do: {:error, :image_hard_limit},
        else: :ok
    end
  end

  # The parent is locked for a reply. Global checks must also serialize
  # matching files across boards. Sort keys to avoid opposing lock orders.
  def confirm_upload(board, thread, attrs, config, repo) do
    if config.duplicate_file_mode == "global" do
      for digest <- attrs |> upload_md5s() |> Enum.uniq() |> Enum.sort() do
        repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", ["file:" <> digest])
      end
    end

    validate_duplicate_upload(board, thread, attrs, config, repo)
  end

  def validate_duplicate_upload(_board, _thread, attrs, _config, _repo)
      when not is_map_key(attrs, "__upload_entries__"),
      do: :ok

  def validate_duplicate_upload(_board, _thread, %{"__upload_entries__" => []}, _config, _repo),
    do: :ok

  def validate_duplicate_upload(_board, _thread, attrs, config, _repo)
      when config.duplicate_file_mode not in ["global", "thread"] do
    duplicate_uploads?(attrs)
  end

  def validate_duplicate_upload(_board, thread, attrs, %{duplicate_file_mode: "thread"}, _repo)
      when is_nil(thread) do
    duplicate_uploads?(attrs)
  end

  def validate_duplicate_upload(_board, thread, attrs, config, repo) do
    with :ok <- duplicate_uploads?(attrs),
         md5s when md5s != [] <- upload_md5s(attrs) do
      duplicate? =
        case config.duplicate_file_mode do
          "global" -> duplicate_md5_exists?(md5s, nil, repo)
          "thread" -> duplicate_md5_exists?(md5s, thread.id, repo)
          _ -> false
        end

      if duplicate?, do: {:error, :duplicate_file}, else: :ok
    else
      [] -> :ok
      {:error, :duplicate_file} = error -> error
    end
  end

  defp cached_reply_count(%Post{cached_reply_count: count}) when is_integer(count) and count >= 0,
    do: count

  defp cached_reply_count(_thread), do: nil

  defp live_reply_count(board, thread, repo) do
    repo.aggregate(
      from(post in Post, where: post.board_id == ^board.id and post.thread_id == ^thread.id),
      :count,
      :id
    )
  end

  defp cached_image_count(%Post{} = thread) do
    cached = thread.cached_image_count
    minimum = primary_post_image_count(thread)

    if is_integer(cached) and cached >= minimum do
      cached
    else
      nil
    end
  end

  defp primary_post_image_count(%Post{file_path: path, file_type: type})
       when is_binary(path) and path != "deleted" and is_binary(type) do
    if String.starts_with?(type, "image/"), do: 1, else: 0
  end

  defp primary_post_image_count(_thread), do: 0

  defp live_image_count(board, thread, repo) do
    images =
      repo.aggregate(
        from(
          post in Post,
          where:
            post.board_id == ^board.id and
              (post.id == ^thread.id or post.thread_id == ^thread.id) and
              like(post.file_type, "image/%")
        ),
        :count,
        :id
      )

    extra_images =
      repo.aggregate(
        from(
          post_file in PostFile,
          join: post in Post,
          on: post_file.post_id == post.id,
          where:
            post.board_id == ^board.id and
              (post.id == ^thread.id or post.thread_id == ^thread.id) and
              like(post_file.file_type, "image/%")
        ),
        :count,
        :id
      )

    images + extra_images
  end

  defp duplicate_uploads?(attrs) do
    md5s = upload_md5s(attrs)

    if Enum.uniq(md5s) != md5s do
      {:error, :duplicate_file}
    else
      :ok
    end
  end

  defp upload_md5s(attrs) do
    attrs
    |> Map.get("__upload_entries__", [])
    |> Enum.map(fn %{metadata: metadata} -> metadata.file_md5 end)
    |> Enum.reject(&is_nil/1)
  end

  defp duplicate_md5_exists?(md5s, nil, repo) do
    repo.exists?(from(post in Post, where: post.file_md5 in ^md5s and not is_nil(post.file_md5))) or
      repo.exists?(
        from(post_file in PostFile,
          where: post_file.file_md5 in ^md5s and not is_nil(post_file.file_md5)
        )
      )
  end

  defp duplicate_md5_exists?(md5s, thread_id, repo) do
    repo.exists?(
      from(post in Post,
        where:
          (post.id == ^thread_id or post.thread_id == ^thread_id) and
            post.file_md5 in ^md5s and not is_nil(post.file_md5)
      )
    ) or
      repo.exists?(
        from(post_file in PostFile,
          join: post in Post,
          on: post_file.post_id == post.id,
          where:
            (post.id == ^thread_id or post.thread_id == ^thread_id) and
              post_file.file_md5 in ^md5s and not is_nil(post_file.file_md5)
        )
      )
  end

  defp present_embed?(attrs) when is_map(attrs) do
    case Map.get(attrs, "embed") do
      value when is_binary(value) -> String.trim(value) != ""
      _ -> false
    end
  end

  defp validate_upload_entry(upload, metadata, config, op?) do
    with :ok <- validate_upload_type(upload, metadata, config, op?),
         :ok <- validate_upload_content(metadata, config),
         :ok <- validate_upload_size(metadata, config) do
      :ok
    end
  end

  defp sample_filename?(uploads) do
    Enum.any?(uploads, fn %Plug.Upload{filename: filename} ->
      filename
      |> String.downcase()
      |> String.contains?(["sample", "p0_master"])
    end)
  end

  defp validate_raw_upload_types(uploads, config, op?) do
    Enum.reduce_while(uploads, :ok, fn upload, :ok ->
      ext = upload.filename |> to_string() |> String.trim() |> Path.extname() |> String.downcase()

      if Uploads.allowed_extension?(ext, config, op?) do
        {:cont, :ok}
      else
        {:halt, {:error, :invalid_file_type}}
      end
    end)
  end

  defp validate_raw_upload_sizes(uploads, config) do
    max_filesize = config.max_filesize

    if is_integer(max_filesize) and max_filesize > 0 do
      with {:ok, sizes} <- raw_upload_sizes(uploads) do
        too_large? =
          if config.multiimage_method == "split" do
            Enum.sum(sizes) > max_filesize
          else
            Enum.any?(sizes, &(&1 > max_filesize))
          end

        if too_large?, do: {:error, :file_too_large}, else: :ok
      end
    else
      :ok
    end
  end

  defp raw_upload_sizes(uploads) do
    Enum.reduce_while(uploads, {:ok, []}, fn upload, {:ok, sizes} ->
      case File.stat(upload.path) do
        {:ok, %{size: size}} -> {:cont, {:ok, [size | sizes]}}
        {:error, _reason} -> {:halt, {:error, :upload_failed}}
      end
    end)
  end

  defp validate_upload_type(%Plug.Upload{} = upload, nil, config, op?),
    do:
      validate_upload_type(
        upload,
        %{ext: upload.filename |> Path.extname() |> String.downcase()},
        config,
        op?
      )

  defp validate_upload_type(_upload, %{ext: ext} = metadata, config, op?) do
    candidate_exts =
      [ext, Map.get(metadata, :source_ext), Map.get(metadata, "source_ext")]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&String.downcase/1)

    if Enum.any?(candidate_exts, &Uploads.allowed_extension?(&1, config, op?)) do
      :ok
    else
      {:error, :invalid_file_type}
    end
  end

  defp validate_upload_size(upload_metadata, config) do
    max_filesize = config.max_filesize

    if is_integer(max_filesize) and max_filesize > 0 and upload_metadata.file_size > max_filesize do
      {:error, :file_too_large}
    else
      :ok
    end
  end

  defp validate_total_upload_size(entries, config) when is_list(entries) do
    max_filesize = config.max_filesize

    cond do
      not (is_integer(max_filesize) and max_filesize > 0) ->
        :ok

      entries == [] ->
        :ok

      config.multiimage_method == "split" ->
        total_size =
          Enum.reduce(entries, 0, fn %{metadata: metadata}, acc ->
            acc + (metadata.file_size || 0)
          end)

        if total_size > max_filesize, do: {:error, :file_too_large}, else: :ok

      true ->
        :ok
    end
  end

  defp validate_upload_content(nil, _config), do: {:error, :upload_failed}

  defp validate_upload_content(metadata, config) when is_map(metadata) do
    cond do
      Uploads.ie_mime_type_exploit?(metadata, config) ->
        {:error, :mime_exploit}

      Uploads.compatible_with_extension?(metadata) ->
        :ok

      Uploads.image_extension?(metadata.ext) ->
        {:error, :invalid_image}

      true ->
        {:error, :invalid_file_type}
    end
  end

  defp validate_image_entry_dimensions(metadata, config) do
    width = metadata.image_width || 0
    height = metadata.image_height || 0

    cond do
      not Uploads.image?(metadata) ->
        :ok

      width < 1 or height < 1 ->
        {:error, :invalid_image}

      config.max_image_width not in [0, nil] and width > config.max_image_width ->
        {:error, :image_too_large}

      config.max_image_height not in [0, nil] and height > config.max_image_height ->
        {:error, :image_too_large}

      true ->
        :ok
    end
  end

  defp body_blank?(nil), do: true

  defp body_blank?(value) when is_binary(value) do
    value
    |> String.replace(~r/\s/u, "")
    |> Kernel.==("")
  end
end
