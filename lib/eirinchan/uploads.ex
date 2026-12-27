defmodule Eirinchan.Uploads do
  @moduledoc """
  Minimal single-file upload storage backed by the board build directory.
  """

  require Logger

  alias Eirinchan.Boards.BoardRecord
  alias Eirinchan.Command
  alias Eirinchan.Posts.Post

  @signature_bytes 64
  @image_extensions [".png", ".jpg", ".jpeg", ".gif", ".bmp", ".webp", ".avif", ".heic"]
  @video_extensions [".webm", ".mp4"]
  @processed_extensions @image_extensions ++ @video_extensions
  @video_codecs %{".webm" => ~w(vp8 vp9 av1), ".mp4" => ~w(h264 hevc vp9 av1 mpeg4)}
  @audio_codecs %{".webm" => ~w(opus vorbis), ".mp4" => ~w(aac opus mp3 ac3 eac3)}
  # ffprobe reports codec IDs, while FFmpeg's whitelist matches decoder names.
  @decoder_aliases %{
    "av1" => ~w(libdav1d libaom-av1),
    "vp8" => ~w(libvpx),
    "vp9" => ~w(libvpx-vp9),
    "opus" => ~w(libopus),
    "vorbis" => ~w(libvorbis),
    "mp3" => ~w(mp3float)
  }
  @codec_whitelists Map.new(@video_codecs, fn {ext, video} ->
                      codecs = video ++ Map.fetch!(@audio_codecs, ext)
                      decoders = Enum.flat_map(codecs, &[&1 | Map.get(@decoder_aliases, &1, [])])
                      {ext, Enum.join(decoders, ",")}
                    end)
                    |> Map.merge(%{
                      ".avif" => "av1,libdav1d,libaom-av1",
                      ".webp" => "webp,libwebp"
                    })

  @spec describe(Plug.Upload.t(), map()) :: {:ok, map()} | {:error, atom()}
  def describe(%Plug.Upload{} = upload, config) do
    Eirinchan.MediaProcessing.run(fn -> do_describe(upload, config) end)
  end

  defp do_describe(upload, config) do
    normalized_name = normalized_input_filename(upload.filename)

    with {:ok, digest} <- file_digest_metadata(upload.path) do
      ext = normalized_name |> Path.extname() |> String.downcase()
      file_type = detect_mime_type(upload.path, normalized_name)
      normalized_ext = normalized_media_extension(ext, file_type)
      media_metadata = maybe_media_metadata(upload.path, file_type, normalized_ext, config)

      metadata = %{
        binary: digest.prefix,
        ext: normalized_ext,
        file_name: normalized_filename(normalized_name, config),
        file_size: digest.size,
        file_type: file_type,
        file_md5: digest.md5,
        image_width: media_metadata.width,
        image_height: media_metadata.height,
        spoiler: false
      }

      normalized_upload_metadata(upload.path, metadata, config)
    else
      {:error, _reason} -> {:error, :upload_failed}
    end
  end

  @spec prepare(Plug.Upload.t(), map(), keyword()) :: {:ok, map()} | {:error, atom()}
  def prepare(%Plug.Upload{} = upload, config, opts \\ []) do
    ext = upload.filename |> Path.extname() |> String.downcase()
    request_id = Logger.metadata()[:request_id]

    with :ok <-
           stage(
             preflight_upload(upload, config, Keyword.get(opts, :op?, false)),
             :preflight,
             ext
           ) do
      Eirinchan.MediaProcessing.run(
        fn ->
          Logger.metadata(request_id: request_id)
          do_prepare(upload, config, opts)
        end,
        cleanup: fn
          {:ok, metadata} -> cleanup_prepared(metadata)
          _ -> :ok
        end
      )
    end
  end

  # Only report bounded categories. Never include paths, command output or image bytes.
  defp stage({:error, reason} = result, stage, ext) do
    format = if ext in @processed_extensions, do: ext, else: "other"
    cause = if is_atom(reason), do: reason, else: :unknown

    Logger.warning(fn ->
      "event " <>
        Jason.encode!(%{
          event: "upload.failed",
          stage: stage,
          format: format,
          cause: cause,
          request_id: Logger.metadata()[:request_id]
        })
    end)

    if stage in [:staging, :thumbnail_staging, :copy, :store, :store_thumbnail],
      do: {:error, :upload_failed},
      else: result
  end

  defp stage(result, _, _), do: result

  defp do_prepare(upload, config, opts) do
    op? = Keyword.get(opts, :op?, false)
    spoiler? = Keyword.get(opts, :spoiler?, false)
    normalized_name = normalized_input_filename(upload.filename)

    with :ok <- preflight_upload(upload, config, op?),
         {:ok, initial_metadata} <-
           stage(
             describe_without_normalizing(upload, normalized_name, config, op?),
             :inspect,
             Path.extname(normalized_name) |> String.downcase()
           ),
         :ok <- stage(validate_video_probe(initial_metadata), :video_probe, initial_metadata.ext),
         staged_metadata <- staged_upload_metadata(initial_metadata),
         {:ok, staged_path} <-
           stage(create_staged_upload_path(staged_metadata.ext), :staging, initial_metadata.ext) do
      with :ok <-
             stage(
               write_staged_upload(upload.path, staged_path, config, initial_metadata),
               if(png_conversion_upload?(initial_metadata), do: :decode, else: :copy),
               initial_metadata.ext
             ),
           :ok <-
             stage(
               normalize_stored_upload(staged_path, config, staged_metadata),
               :normalize,
               initial_metadata.ext
             ),
           {:ok, prepared_metadata} <-
             stage(
               refresh_stored_metadata(staged_path, staged_metadata, config),
               :metadata,
               initial_metadata.ext
             ),
           prepared_metadata <- Map.put(prepared_metadata, :spoiler, spoiler?),
           {:ok, staged_thumb_path} <-
             stage(
               create_staged_thumbnail_path(thumbnail_extension(prepared_metadata, config)),
               :thumbnail_staging,
               initial_metadata.ext
             ) do
        case stage(
               generate_thumbnail(staged_path, staged_thumb_path, config, prepared_metadata, op?),
               :thumbnail,
               initial_metadata.ext
             ) do
          :ok ->
            {:ok,
             prepared_metadata
             |> Map.put(:prepared_upload, true)
             |> Map.put(:staged_path, staged_path)
             |> Map.put(:source_upload_path, upload.path)
             |> Map.put(:staged_thumb_path, staged_thumb_path)}

          {:error, reason} ->
            cleanup_prepared(%{staged_path: staged_path, staged_thumb_path: staged_thumb_path})
            {:error, reason}
        end
      else
        {:error, reason} ->
          cleanup_prepared(%{staged_path: staged_path})
          {:error, reason}
      end
    end
  end

  @doc false
  def preflight_upload(%Plug.Upload{} = upload, config, op? \\ false) do
    ext = upload.filename |> normalized_input_filename() |> Path.extname() |> String.downcase()

    with true <- allowed_extension?(ext, config, op?),
         :ok <- validate_upload_size_early(upload, config),
         {:ok, prefix} <- read_upload_prefix(upload.path),
         true <- permitted_signature?(ext, prefix, config, op?) do
      :ok
    else
      false when ext in @image_extensions -> {:error, :mime_exploit}
      false -> {:error, :invalid_file_type}
      {:error, _reason} = error -> error
    end
  end

  @doc false
  def allowed_extension?(ext, config, op?) when is_binary(ext) and is_map(config) do
    allowed =
      if op? and is_list(Map.get(config, :allowed_ext_files_op)) do
        Map.get(config, :allowed_ext_files_op)
      else
        Map.get(config, :allowed_ext_files, [])
      end

    ext in Enum.map(allowed, &String.downcase(to_string(&1)))
  end

  def allowed_extension?(_ext, _config, _op?), do: false

  @spec store(BoardRecord.t(), Post.t(), Plug.Upload.t(), map()) ::
          {:ok, map()} | {:error, atom()}
  def store(%BoardRecord{} = board, %Post{} = post, %Plug.Upload{} = upload, config) do
    with {:ok, metadata} <- prepare(upload, config, op?: is_nil(post.thread_id)) do
      finalize(board, post, config, metadata, nil)
    end
  end

  @spec store(BoardRecord.t(), Post.t(), Plug.Upload.t(), map(), map()) ::
          {:ok, map()} | {:error, atom()}
  def store(%BoardRecord{} = board, %Post{} = post, %Plug.Upload{} = upload, config, metadata) do
    _ = upload
    finalize(board, post, config, metadata, nil)
  end

  @spec store(BoardRecord.t(), Post.t(), Plug.Upload.t(), map(), map(), String.t() | nil) ::
          {:ok, map()} | {:error, atom()}
  def store(
        %BoardRecord{} = board,
        %Post{} = post,
        %Plug.Upload{} = upload,
        config,
        metadata,
        suffix
      ) do
    _ = upload
    finalize(board, post, config, metadata, suffix)
  end

  defp validate_upload_size_early(%Plug.Upload{path: path}, config) do
    max_filesize = config[:max_filesize] || 10 * 1024 * 1024

    if is_integer(max_filesize) and max_filesize > 0 do
      case File.stat(path) do
        {:ok, %{size: size}} when size > max_filesize -> {:error, :file_too_large}
        {:ok, _stat} -> :ok
        {:error, _reason} -> {:error, :upload_failed}
      end
    else
      :ok
    end
  end

  defp read_upload_prefix(path) do
    case File.open(path, [:read, :binary]) do
      {:ok, file} ->
        result = IO.binread(file, @signature_bytes)
        File.close(file)

        case result do
          prefix when is_binary(prefix) -> {:ok, prefix}
          _ -> {:error, :upload_failed}
        end

      {:error, _reason} ->
        {:error, :upload_failed}
    end
  end

  # Only consider a filename correction between two permitted image formats.
  # The worker confirms the signature against the detected MIME before decoding.
  defp permitted_signature?(ext, prefix, config, op?) do
    expected_file_signature?(ext, prefix) or
      (ext in @image_extensions and
         Enum.any?(@image_extensions, fn candidate ->
           expected_file_signature?(candidate, prefix) and allowed_extension?(candidate, config, op?)
         end))
  end

  defp expected_file_signature?(".png", <<0x89, "PNG\r\n", 0x1A, "\n", _::binary>>), do: true

  defp expected_file_signature?(ext, <<0xFF, 0xD8, 0xFF, _::binary>>)
       when ext in [".jpg", ".jpeg"], do: true

  defp expected_file_signature?(".gif", <<signature::binary-size(6), _::binary>>),
    do: signature in ["GIF87a", "GIF89a"]

  defp expected_file_signature?(".bmp", <<"BM", _::binary>>), do: true

  defp expected_file_signature?(".webp", <<"RIFF", _size::binary-size(4), "WEBP", _::binary>>),
    do: true

  defp expected_file_signature?(".avif", <<_size::binary-size(4), "ftyp", brands::binary>>),
    do: String.contains?(brands, ["avif", "avis"])

  defp expected_file_signature?(".heic", <<_size::binary-size(4), "ftyp", brands::binary>>),
    do: String.contains?(brands, ["heic", "heix", "hevc", "hevx", "heim", "heis", "hevm", "hevs"])

  defp expected_file_signature?(".webm", <<0x1A, 0x45, 0xDF, 0xA3, _::binary>>), do: true
  defp expected_file_signature?(".mp4", <<_size::binary-size(4), "ftyp", _::binary>>), do: true
  defp expected_file_signature?(ext, _prefix) when ext in @processed_extensions, do: false
  defp expected_file_signature?(_ext, _prefix), do: true

  @spec finalize(BoardRecord.t(), Post.t(), map(), map(), String.t() | nil) ::
          {:ok, map()} | {:error, atom()}
  def finalize(
        %BoardRecord{} = board,
        %Post{} = post,
        config,
        metadata,
        suffix \\ nil
      ) do
    base_name = unique_timestamp_base_name(board, post, config, metadata.ext, suffix)
    storage_name = "#{base_name}#{metadata.ext}"
    destination = Path.join([board_root(), board.uri, config.dir.img, storage_name])
    thumb_ext = thumbnail_extension(metadata, config)
    thumb_name = "#{base_name}s#{thumb_ext}"
    thumb_destination = Path.join([board_root(), board.uri, config.dir.thumb, thumb_name])

    with :ok <- stage(File.mkdir_p(Path.dirname(destination)), :store, metadata.ext),
         :ok <-
           stage(File.mkdir_p(Path.dirname(thumb_destination)), :store_thumbnail, metadata.ext),
         :ok <-
           stage(
             move_to_destination(Map.get(metadata, :staged_path), destination),
             :store,
             metadata.ext
           ) do
      with :ok <-
             stage(
               move_to_destination(Map.get(metadata, :staged_thumb_path), thumb_destination),
               :store_thumbnail,
               metadata.ext
             ) do
        source_upload_path = Map.get(metadata, :source_upload_path)
        if is_binary(source_upload_path), do: File.rm(source_upload_path)

        {:ok,
         Map.merge(drop_prepared_paths(metadata), %{
           file_path: "/#{board.uri}/#{config.dir.img}#{storage_name}",
           thumb_path: "/#{board.uri}/#{config.dir.thumb}#{thumb_name}"
         })}
      else
        {:error, reason} ->
          _ = File.rm(destination)
          _ = File.rm(thumb_destination)
          {:error, reason}
      end
    end
  end

  @spec remove(String.t() | nil) :: :ok
  def remove(nil), do: :ok

  def remove(file_path) when is_binary(file_path) do
    _ = File.rm(filesystem_path(file_path))
    :ok
  end

  @spec relocate(String.t() | nil, String.t() | nil) :: :ok | {:error, atom()}
  def relocate(nil, nil), do: :ok
  def relocate(path, path) when is_binary(path), do: :ok
  def relocate(nil, _destination), do: :ok

  def relocate(source_path, destination_path)
      when is_binary(source_path) and is_binary(destination_path) do
    source = filesystem_path(source_path)
    destination = filesystem_path(destination_path)

    if source == destination do
      :ok
    else
      destination
      |> Path.dirname()
      |> File.mkdir_p!()

      case move_to_destination(source, destination) do
        :ok -> :ok
        {:error, _reason} -> {:error, :upload_failed}
      end
    end
  end

  @spec filesystem_path(String.t()) :: String.t()
  def filesystem_path(file_path) do
    sanitized =
      file_path
      |> String.trim_leading("/")
      |> Path.split()
      |> Enum.reject(&(&1 in [".", ".."]))

    Path.join([board_root() | sanitized])
  end

  @doc false
  @spec prepare_spoiler_thumbnail(String.t(), String.t() | nil, map()) ::
          {:ok, String.t() | nil} | {:error, atom()}
  def prepare_spoiler_thumbnail(_board_uri, nil, _config), do: {:ok, nil}

  def prepare_spoiler_thumbnail(board_uri, file_path, config)
      when is_binary(board_uri) and is_binary(file_path) do
    with true <- board_uri not in ["", ".", ".."] and board_uri == Path.basename(board_uri),
         {:ok, directory_parts} <- spoiler_directory(config),
         ["", ^board_uri | relative] <- String.split(file_path, "/"),
         true <- Enum.drop(relative, -1) == directory_parts,
         filename when is_binary(filename) <- List.last(relative),
         true <- filename == Path.basename(filename),
         extension <- filename |> Path.extname() |> String.downcase(),
         {:ok, _} <- spoiler_thumbnail_format(extension),
         :ok <- safe_spoiler_source(board_uri, directory_parts, filename) do
      nonce = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
      staged_dir = Path.join(staging_root(), "spoiler-#{nonce}")
      staged_file = Path.join(staged_dir, "thumbnail#{extension}")
      new_path = Path.dirname(file_path) <> "/spoiler-#{nonce}#{extension}"

      Eirinchan.MediaProcessing.run(
        fn ->
          with :ok <- File.mkdir_p(staging_root()),
               :ok <- File.mkdir(staged_dir) do
            try do
              with :ok <- File.chmod(staged_dir, 0o700),
                   :ok <- File.cp(filesystem_path(file_path), staged_file),
                   :ok <- generate_spoiler_thumbnail(staged_file, config),
                   :ok <- publish_spoiler_thumbnail(staged_file, filesystem_path(new_path)) do
                {:ok, new_path}
              else
                _ -> {:error, :upload_failed}
              end
            after
              _ = File.rm(staged_file)
              _ = File.rm(staged_file <> ".blur" <> extension)
              _ = File.rmdir(staged_dir)
            end
          else
            _ -> {:error, :upload_failed}
          end
        end,
        cleanup: fn
          {:ok, path} -> remove(path)
          _ -> :ok
        end
      )
    else
      _ -> {:error, :upload_failed}
    end
  end

  # Reject symlinked board/thumbnail paths and files; the configured root is
  # trusted, but a path from stored metadata must stay inside that root.
  defp spoiler_directory(config) do
    directory = config |> Map.get(:dir, %{}) |> Map.get(:thumb, "thumb/")

    if is_binary(directory) and not String.starts_with?(directory, "/") do
      parts = directory |> String.trim_trailing("/") |> String.split("/")

      if Enum.all?(parts, &(&1 not in ["", ".", ".."] and not String.contains?(&1, "\\"))),
        do: {:ok, parts},
        else: {:error, :upload_failed}
    else
      {:error, :upload_failed}
    end
  end

  defp safe_spoiler_source(board_uri, directory_parts, filename) do
    root = board_root()
    directories = Enum.scan([board_uri | directory_parts], root, &Path.join(&2, &1))

    if Enum.all?(directories, fn path ->
         match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))
       end) do
      case File.lstat(Path.join(List.last(directories), filename)) do
        {:ok, %File.Stat{type: :regular}} -> :ok
        _ -> {:error, :upload_failed}
      end
    else
      {:error, :upload_failed}
    end
  end

  defp publish_spoiler_thumbnail(source, destination) do
    with {:ok, bytes} <- File.read(source),
         {:ok, output} <- File.open(destination, [:write, :binary, :exclusive]) do
      try do
        write_result = IO.binwrite(output, bytes)
        close_result = File.close(output)

        if write_result == :ok and close_result == :ok and File.chmod(destination, 0o644) == :ok do
          :ok
        else
          _ = File.rm(destination)
          {:error, :upload_failed}
        end
      catch
        kind, reason ->
          _ = File.close(output)
          _ = File.rm(destination)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end
    else
      _ -> {:error, :upload_failed}
    end
  end

  def cleanup_prepared(metadata) when is_map(metadata) do
    metadata
    |> prepared_paths()
    |> Enum.each(fn path ->
      if is_binary(path) do
        _ = File.rm(path)
      end
    end)

    :ok
  end

  def cleanup_prepared(_metadata), do: :ok

  @spec regenerate_thumbnail(String.t(), String.t(), map(), map(), boolean()) ::
          :ok | {:error, atom()}
  def regenerate_thumbnail(source_path, destination_path, config, metadata, op?)
      when is_binary(source_path) and is_binary(destination_path) do
    Eirinchan.MediaProcessing.run(fn ->
      destination_path |> Path.dirname() |> File.mkdir_p!()
      generate_thumbnail(source_path, destination_path, config, metadata, op?)
    end)
  end

  @spec board_root() :: String.t()
  def board_root do
    Application.fetch_env!(:eirinchan, :build_output_root)
  end

  def image?(%{file_type: file_type, ext: ext}) when is_binary(file_type),
    do: String.starts_with?(file_type, "image/") and image_extension?(ext)

  def image?(%{file_type: file_type}) when is_binary(file_type),
    do: String.starts_with?(file_type, "image/")

  def image?(_metadata), do: false

  def compatible_with_extension?(%{ext: ext, file_type: file_type}),
    do: compatible_with_extension?(ext, file_type)

  def compatible_with_extension?(ext, file_type)
      when is_binary(ext) and is_binary(file_type) do
    cond do
      ext in [".jpg", ".jpeg"] ->
        file_type == "image/jpeg"

      ext == ".png" ->
        file_type == "image/png"

      ext == ".gif" ->
        file_type == "image/gif"

      ext == ".bmp" ->
        file_type in ["image/bmp", "image/x-ms-bmp"]

      ext == ".webp" ->
        file_type == "image/webp"

      ext == ".avif" ->
        file_type == "image/avif"

      ext == ".heic" ->
        file_type in ["image/heic", "image/heif"]

      ext == ".svg" ->
        file_type == "image/svg+xml"

      ext == ".jxl" ->
        file_type == "image/jxl"

      ext == ".webm" ->
        file_type == "video/webm"

      ext == ".mp4" ->
        file_type in ["video/mp4", "application/mp4"]

      ext == ".ogg" ->
        file_type in ["audio/ogg", "application/ogg"]

      ext == ".swf" ->
        file_type in ["application/x-shockwave-flash", "application/vnd.adobe.flash.movie"]

      ext == ".txt" ->
        file_type == "inode/x-empty" or String.starts_with?(file_type, "text/")

      true ->
        true
    end
  end

  def compatible_with_extension?(_ext, _file_type), do: false

  def ie_mime_type_exploit?(metadata, config) when is_map(metadata) do
    regex = Map.get(config, :ie_mime_type_detection)

    cond do
      regex in [false, nil, ""] ->
        false

      not image_extension?(Map.get(metadata, :ext)) ->
        false

      true ->
        metadata
        |> Map.get(:binary, "")
        |> binary_prefix(255)
        |> then(fn prefix ->
          case compile_config_regex(regex) do
            {:ok, compiled} -> Regex.match?(compiled, prefix)
            :error -> false
          end
        end)
    end
  end

  def ie_mime_type_exploit?(_metadata, _config), do: false

  def image_extension?(ext) when is_binary(ext), do: ext in @image_extensions
  def image_extension?(_ext), do: false

  def video_extension?(ext) when is_binary(ext), do: ext in @video_extensions
  def video_extension?(_ext), do: false

  defp png_conversion_upload?(%{ext: ext}) when ext in [".avif", ".webp", ".heic"], do: true

  defp png_conversion_upload?(%{file_type: file_type})
       when file_type in ["image/avif", "image/webp", "image/heic", "image/heif"],
       do: true

  defp png_conversion_upload?(_metadata), do: false

  defp maybe_media_metadata(path, file_type, ext, config) do
    cond do
      image?(%{file_type: file_type, ext: ext}) ->
        case image_metadata(path) do
          {:ok, data} -> data
          {:error, :invalid_image} -> %{width: nil, height: nil}
        end

      video_extension?(ext) ->
        case video_metadata(path, ext, config) do
          {:ok, data} -> data
          {:error, _reason} -> %{width: nil, height: nil}
        end

      true ->
        %{width: nil, height: nil}
    end
  end

  defp checked_image_name(name, ext, prefix, file_type, config, op?) when ext in @image_extensions do
    detected = canonical_extension_for_file_type(file_type)

    cond do
      expected_file_signature?(ext, prefix) ->
        {:ok, name}

      detected in @image_extensions and expected_file_signature?(detected, prefix) and
          allowed_extension?(detected, config, op?) ->
        {:ok, replace_extension(name, detected)}

      true ->
        {:error, :mime_exploit}
    end
  end

  defp checked_image_name(name, _, _, _, _, _), do: {:ok, name}

  defp describe_without_normalizing(%Plug.Upload{} = upload, normalized_name, config, op?) do
    ext = normalized_name |> Path.extname() |> String.downcase()

    with {:ok, digest} <- file_digest_metadata(upload.path),
         file_type <- detect_mime_type(upload.path, normalized_name),
         prefix <- binary_prefix(digest.prefix, @signature_bytes),
         {:ok, name} <- checked_image_name(normalized_name, ext, prefix, file_type, config, op?) do
      normalized_ext = normalized_media_extension(ext, file_type)
      media_metadata = maybe_media_metadata(upload.path, file_type, normalized_ext, config)

      {:ok,
       %{
         binary: digest.prefix,
         ext: normalized_ext,
         file_name: normalized_filename(name, config),
         file_size: digest.size,
         file_type: file_type,
         file_md5: digest.md5,
         image_width: media_metadata.width,
         image_height: media_metadata.height,
         spoiler: false
       }}
    else
      {:error, :mime_exploit} = error -> error
      {:error, _reason} -> {:error, :upload_failed}
    end
  end

  defp binary_prefix(value, count) when is_binary(value) and is_integer(count) and count >= 0 do
    max = min(byte_size(value), count)
    binary_part(value, 0, max)
  end

  defp binary_prefix(_value, _count), do: ""

  defp compile_config_regex(%Regex{} = regex), do: {:ok, regex}

  defp compile_config_regex(pattern) when is_binary(pattern) do
    case Regex.run(~r{\A/(.*)/([a-z]*)\z}s, pattern, capture: :all_but_first) do
      [source, modifiers] ->
        Regex.compile(source, regex_options(modifiers))

      _ ->
        :error
    end
  end

  defp compile_config_regex(_pattern), do: :error

  defp regex_options(modifiers) do
    modifiers
    |> String.graphemes()
    |> Enum.reduce("", fn
      "i", acc -> acc <> "i"
      "m", acc -> acc <> "m"
      "s", acc -> acc <> "s"
      "u", acc -> acc <> "u"
      _, acc -> acc
    end)
  end

  defp detect_mime_type(path, normalized_name) do
    case Command.run("file", ["--mime-type", "-b", path], stderr_to_stdout: true) do
      {output, 0} ->
        case String.trim(output) do
          "" -> MIME.from_path(normalized_name)
          mime_type -> mime_type
        end

      _ ->
        MIME.from_path(normalized_name)
    end
  end

  defp move_to_destination(source, destination) do
    case rename_upload(source, destination) do
      :ok ->
        _ = File.chmod(destination, 0o644)
        :ok

      {:error, _reason} ->
        case File.cp(source, destination) do
          :ok ->
            _ = File.rm(source)
            _ = File.chmod(destination, 0o644)
            :ok

          {:error, _copy_reason} ->
            {:error, :upload_failed}
        end
    end
  end

  defp rename_upload(source, destination) do
    if Process.get(:eirinchan_force_rename_failure) do
      {:error, :forced}
    else
      File.rename(source, destination)
    end
  end

  defp unique_timestamp_base_name(board, post, config, ext, suffix) do
    timestamp =
      post
      |> post_timestamp()
      |> DateTime.to_unix(:millisecond)

    resolve_timestamp_base_name(board, config, timestamp, ext, suffix)
  end

  defp resolve_timestamp_base_name(board, config, timestamp, ext, suffix) do
    base =
      timestamp
      |> Integer.to_string()
      |> then(fn value -> if is_binary(suffix), do: "#{value}-#{suffix}", else: value end)

    img_path = Path.join([board_root(), board.uri, config.dir.img, "#{base}#{ext}"])

    thumb_ext =
      thumbnail_extension(
        %{
          ext: ext,
          file_type: ext |> MIME.type() |> to_string()
        },
        config
      )

    thumb_path = Path.join([board_root(), board.uri, config.dir.thumb, "#{base}s#{thumb_ext}"])

    if File.exists?(img_path) or File.exists?(thumb_path) do
      resolve_timestamp_base_name(board, config, timestamp + 1, ext, suffix)
    else
      base
    end
  end

  defp post_timestamp(%Post{inserted_at: %DateTime{} = inserted_at}), do: inserted_at

  defp post_timestamp(%Post{inserted_at: %NaiveDateTime{} = inserted_at}),
    do: DateTime.from_naive!(inserted_at, "Etc/UTC")

  defp post_timestamp(_post), do: DateTime.utc_now()

  defp normalize_stored_upload(path, config, metadata) do
    if image?(metadata) do
      args =
        []
        |> maybe_add_auto_orient(config)
        |> maybe_add_strip_exif(config)
        |> Kernel.++([path])

      case args do
        [^path] ->
          :ok

        _ ->
          case Command.run("mogrify", args, stderr_to_stdout: true) do
            {_output, 0} -> :ok
            _ -> {:error, :upload_failed}
          end
      end
    else
      :ok
    end
  end

  defp create_staged_upload_path(ext) do
    path = Path.join(staging_root(), "upload-#{System.unique_integer([:positive])}#{ext}")

    with :ok <- File.mkdir_p(Path.dirname(path)), do: {:ok, path}
  end

  defp create_staged_thumbnail_path(ext) do
    path = Path.join(staging_root(), "thumb-#{System.unique_integer([:positive])}#{ext}")

    with :ok <- File.mkdir_p(Path.dirname(path)), do: {:ok, path}
  end

  defp staging_root do
    Path.join(System.tmp_dir!(), "eirinchan-upload-staging")
  end

  defp maybe_add_auto_orient(args, config) do
    if Map.get(config, :convert_auto_orient, true), do: args ++ ["-auto-orient"], else: args
  end

  defp maybe_add_strip_exif(args, config) do
    if Map.get(config, :strip_exif, true), do: args ++ ["-strip"], else: args
  end

  defp staged_upload_metadata(metadata) do
    if png_conversion_upload?(metadata) do
      metadata
      |> Map.put(:source_ext, metadata.ext)
      |> Map.put(:source_file_type, metadata.file_type)
      |> Map.put(:ext, ".png")
      |> Map.put(:file_type, "image/png")
      |> Map.update!(:file_name, &replace_extension(&1, ".png"))
    else
      metadata
    end
  end

  defp write_staged_upload(source_path, staged_path, config, metadata) do
    if png_conversion_upload?(metadata) do
      convert_to_png(source_path, staged_path, config, metadata.ext)
    else
      File.cp(source_path, staged_path)
    end
  end

  defp convert_to_png(source_path, destination_path, _config, ".heic") do
    case Command.run("convert", [source_path <> "[0]", destination_path], stderr_to_stdout: true) do
      {_output, 0} ->
        if File.exists?(destination_path), do: :ok, else: {:error, :invalid_image}

      _ ->
        {:error, :invalid_image}
    end
  end

  defp convert_to_png(source_path, destination_path, config, source_ext) do
    ffmpeg = get_in(config, [:webm, :ffmpeg_path]) || "ffmpeg"

    case Command.run(
           ffmpeg,
           [
             "-y",
             "-nostdin",
             "-hide_banner",
             "-loglevel",
             "error",
             "-codec_whitelist",
             codec_whitelist(source_ext),
             "-i",
             source_path,
             "-frames:v",
             "1",
             destination_path
           ],
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        if File.exists?(destination_path), do: :ok, else: {:error, :invalid_image}

      _ ->
        {:error, :invalid_image}
    end
  end

  defp replace_extension(filename, replacement_ext) when is_binary(filename) do
    original_ext = Path.extname(filename)

    filename
    |> Path.basename(original_ext)
    |> Kernel.<>(replacement_ext)
  end

  defp normalized_upload_metadata(path, metadata, config) do
    if image?(metadata) do
      temp_path = "#{path}.normalized"

      with :ok <- File.cp(path, temp_path),
           :ok <- normalize_stored_upload(temp_path, config, metadata),
           {:ok, normalized} <- refresh_stored_metadata(temp_path, metadata, config) do
        _ = File.rm(temp_path)
        {:ok, normalized}
      else
        {:error, reason} ->
          _ = File.rm(temp_path)
          {:error, reason}
      end
    else
      {:ok, metadata}
    end
  end

  defp prepared_paths(metadata) do
    [
      Map.get(metadata, :staged_path),
      Map.get(metadata, :staged_thumb_path)
    ]
  end

  defp drop_prepared_paths(metadata) do
    metadata
    |> Map.delete(:prepared_upload)
    |> Map.delete(:staged_path)
    |> Map.delete(:staged_thumb_path)
    |> Map.delete(:source_upload_path)
  end

  defp refresh_stored_metadata(path, metadata, config) do
    with {:ok, digest} <- file_digest_metadata(path) do
      file_type = detect_mime_type(path, metadata.file_name)
      normalized_ext = normalized_media_extension(metadata.ext, file_type)
      media_metadata = maybe_media_metadata(path, file_type, normalized_ext, config)

      {:ok,
       metadata
       |> Map.put(:binary, digest.prefix)
       |> Map.put(:ext, normalized_ext)
       |> Map.put(:file_size, digest.size)
       |> Map.put(:file_type, file_type)
       |> Map.put(:file_md5, digest.md5)
       |> Map.put(:image_width, media_metadata.width)
       |> Map.put(:image_height, media_metadata.height)}
    else
      {:error, _reason} -> {:error, :upload_failed}
    end
  end

  defp file_digest_metadata(path) do
    max_prefix = 255

    digest =
      path
      |> File.stream!(64 * 1024, [])
      |> Enum.reduce(%{hash: :crypto.hash_init(:md5), size: 0, prefix: []}, fn chunk, acc ->
        prefix =
          if IO.iodata_length(acc.prefix) >= max_prefix do
            acc.prefix
          else
            remaining = max_prefix - IO.iodata_length(acc.prefix)
            [acc.prefix | binary_part(chunk, 0, min(byte_size(chunk), remaining))]
          end

        %{
          hash: :crypto.hash_update(acc.hash, chunk),
          size: acc.size + byte_size(chunk),
          prefix: prefix
        }
      end)

    {:ok,
     %{
       size: digest.size,
       md5: digest.hash |> :crypto.hash_final() |> Base.encode64(),
       prefix: IO.iodata_to_binary(digest.prefix)
     }}
  rescue
    _error ->
      {:error, :upload_failed}
  end

  defp image_metadata(path) do
    case Command.run("identify", ["-format", "%w %h", first_frame_path(path)],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        case Regex.scan(~r/\d+/, output) |> Enum.map(&hd/1) do
          [width, height | _rest] ->
            {:ok, %{width: String.to_integer(width), height: String.to_integer(height)}}

          _ ->
            {:error, :invalid_image}
        end

      _ ->
        {:error, :invalid_image}
    end
  end

  defp generate_thumbnail(source, destination, config, metadata, op?) do
    cond do
      image?(metadata) ->
        case render_image_preview(source, destination, config, metadata, op?) do
          {:error, :upload_failed} = error ->
            if animated_gif_thumb?(source, config) do
              # Coalescing or blurring a full animation can exhaust the command budget.
              # Retry only the preview, including the normal spoiler treatment.
              Logger.warning("Animated GIF preview failed, retrying the first frame")
              still = Map.put(config, :thumb_keep_animation_frames, 1)
              render_image_preview(source, destination, still, metadata, op?)
            else
              error
            end

          result ->
            result
        end

      video_extension?(metadata.ext) and get_in(config, [:webm, :use_ffmpeg]) ->
        with :ok <- generate_video_thumbnail(source, destination, config, metadata, op?),
             :ok <- maybe_compress_jpeg_thumbnail(destination, config) do
          if Map.get(metadata, :spoiler),
            do: generate_spoiler_thumbnail(destination, config),
            else: :ok
        end

      true ->
        generate_placeholder_thumbnail(destination, config, metadata)
    end
  end

  defp render_image_preview(source, destination, config, metadata, op?) do
    with :ok <- generate_image_thumbnail(source, destination, config, metadata, op?),
         :ok <- maybe_compress_jpeg_thumbnail(destination, config) do
      if Map.get(metadata, :spoiler),
        do: generate_spoiler_thumbnail(destination, config),
        else: :ok
    end
  end

  defp generate_image_thumbnail(source, destination, config, metadata, op?) do
    cond do
      animated_gif_thumb?(source, config) and large_gif_preview?(metadata, config) ->
        generate_scaled_gif(source, destination, config, op?)

      animated_gif_thumb?(source, config) ->
        generate_animated_gif_thumbnail(source, destination, config, op?)

      minimum_copy_resize?(source, config) ->
        case File.cp(source, destination) do
          :ok -> :ok
          {:error, _reason} -> {:error, :upload_failed}
        end

      true ->
        geometry = image_thumbnail_geometry(config, op?)

        case Command.run(
               "convert",
               image_thumbnail_args(source, destination, geometry, config),
               stderr_to_stdout: true
             ) do
          {_output, 0} -> :ok
          _ -> {:error, :upload_failed}
        end
    end
  end

  # ImageMagick coalesces full-size Q16 RGBA frames before resizing. Switch
  # renderers when that sequence alone could exceed its 256 MiB memory limit.
  defp large_gif_preview?(%{image_width: w, image_height: h}, config)
       when is_integer(w) and is_integer(h) do
    w * h * config.thumb_keep_animation_frames * 8 > 256 * 1024 * 1024
  end

  defp large_gif_preview?(_, _), do: false

  defp generate_scaled_gif(source, destination, config, op?) do
    ffmpeg = get_in(config, [:webm, :ffmpeg_path]) || "ffmpeg"

    {w, h} =
      if op?,
        do: {config.thumb_op_width, config.thumb_op_height},
        else: {config.thumb_width, config.thumb_height}

    # Buffer only thumbnail-sized frames for palette generation.
    frames = min(config.thumb_keep_animation_frames, max(1, div(16_777_216, max(w * h, 1))))

    filter =
      "trim=end_frame=#{frames},scale=#{w}:#{h}:force_original_aspect_ratio=decrease:flags=lanczos," <>
        "split[a][b];[a]palettegen[p];[b][p]paletteuse=dither=bayer"

    args =
      ~w(-nostdin -y -v error -max_pixels 16777216 -codec_whitelist gif -f gif -i) ++
        [
          source,
          "-vf",
          filter,
          "-fps_mode",
          "passthrough",
          "-loop",
          "0",
          "-frames:v",
          to_string(frames),
          destination
        ]

    case Command.run(ffmpeg, args, stderr_to_stdout: true) do
      {_, 0} ->
        :ok

      {_, status} ->
        Logger.warning("Scaled GIF thumbnail conversion exited with status #{status}")
        {:error, :upload_failed}
    end
  end

  defp generate_animated_gif_thumbnail(source, destination, config, op?) do
    geometry = image_thumbnail_geometry(config, op?)
    frames = max(Map.get(config, :thumb_keep_animation_frames, 1) - 1, 0)
    source_frames = "#{source}[0-#{frames}]"

    case Command.run(
           "convert",
           [
             source_frames,
             "-coalesce",
             "-thumbnail",
             geometry,
             "-layers",
             "Optimize",
             destination
           ],
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        :ok

      {_output, status} ->
        Logger.warning("GIF thumbnail conversion exited with status #{status}")
        {:error, :upload_failed}
    end
  end

  defp first_frame_path(path) when is_binary(path) do
    case String.downcase(Path.extname(path)) do
      ext when ext in [".gif", ".webp", ".heic"] -> path <> "[0]"
      _ -> path
    end
  end

  defp image_thumbnail_geometry(config, true),
    do: "#{config.thumb_op_width}x#{config.thumb_op_height}"

  defp image_thumbnail_geometry(config, false),
    do: "#{config.thumb_width}x#{config.thumb_height}"

  defp minimum_copy_resize?(source, config) do
    config.minimum_copy_resize and
      Path.extname(source) == ".png" and
      case image_metadata(source) do
        {:ok, %{width: width, height: height}} ->
          width <= config.thumb_width and height <= config.thumb_height

        _ ->
          false
      end
  end

  defp animated_gif_thumb?(source, config) do
    String.downcase(Path.extname(source)) == ".gif" and
      gif_thumbnail_extension(config) == ".gif" and
      max(Map.get(config, :thumb_keep_animation_frames, 1), 1) > 1
  end

  defp image_thumbnail_args(source, destination, geometry, config) do
    []
    |> Kernel.++([first_frame_path(source)])
    |> maybe_add_thumbnail_auto_orient(config)
    |> Kernel.++(["-thumbnail", geometry, destination])
  end

  defp maybe_add_thumbnail_auto_orient(args, config) do
    if Map.get(config, :convert_auto_orient, true), do: args ++ ["-auto-orient"], else: args
  end

  defp generate_placeholder_thumbnail(destination, config, metadata) do
    case file_icon_source(config, metadata) do
      nil ->
        generate_placeholder_label_thumbnail(destination, config, metadata)

      icon_source ->
        case File.cp(icon_source, destination) do
          :ok -> :ok
          {:error, _reason} -> {:error, :upload_failed}
        end
    end
  end

  defp generate_placeholder_label_thumbnail(destination, config, metadata) do
    size = "#{config.thumb_width}x#{config.thumb_height}"

    label =
      metadata.file_name
      |> Path.extname()
      |> String.trim_leading(".")
      |> String.upcase()
      |> case do
        "" -> "FILE"
        ext -> ext
      end

    case Command.run(
           "convert",
           [
             "-size",
             size,
             "xc:#f1ede3",
             "-fill",
             "#3b3426",
             "-gravity",
             "center",
             "-pointsize",
             "28",
             "-annotate",
             "0",
             label,
             destination
           ],
           stderr_to_stdout: true
         ) do
      {_output, 0} -> :ok
      _ -> {:error, :upload_failed}
    end
  end

  defp file_icon_source(config, metadata) do
    ext = metadata.ext || ""
    ext_without_dot = String.trim_leading(ext, ".")

    icon_name =
      Map.get(config.file_icons || %{}, ext) ||
        Map.get(config.file_icons || %{}, ext_without_dot) ||
        Map.get(config.file_icons || %{}, "default")

    cond do
      not is_binary(icon_name) ->
        nil

      is_binary(config.file_thumb) and String.contains?(config.file_thumb, "%s") ->
        path = String.replace(config.file_thumb, "%s", icon_name)
        if File.exists?(path), do: path, else: nil

      File.exists?(icon_name) ->
        icon_name

      true ->
        resolve_bundled_icon(icon_name)
    end
  end

  defp resolve_bundled_icon(icon_name) do
    candidates = [
      Path.join(Application.app_dir(:eirinchan, "priv/static/static"), icon_name),
      Path.join(Application.app_dir(:eirinchan, "priv/static"), icon_name)
    ]

    Enum.find(candidates, &File.exists?/1)
  end

  defp generate_spoiler_thumbnail(destination, config) do
    extension = destination |> Path.extname() |> String.downcase()

    with {:ok, format} <- spoiler_thumbnail_format(extension) do
      temp_destination = destination <> ".blur#{extension}"

      args =
        spoiler_thumbnail_input_args(destination, extension) ++
          ["-blur", "0x8", "-strip"] ++
          spoiler_thumbnail_quality_args(extension, config) ++
          ["#{format}:#{temp_destination}"]

      case Command.run("convert", args, stderr_to_stdout: true) do
        {_output, 0} ->
          case File.rename(temp_destination, destination) do
            :ok ->
              :ok

            {:error, _reason} ->
              _ = File.rm(temp_destination)
              {:error, :upload_failed}
          end

        _ ->
          _ = File.rm(temp_destination)
          {:error, :upload_failed}
      end
    end
  end

  defp spoiler_thumbnail_format(extension) when extension in [".jpg", ".jpeg"], do: {:ok, "JPEG"}
  defp spoiler_thumbnail_format(".png"), do: {:ok, "PNG"}
  defp spoiler_thumbnail_format(".gif"), do: {:ok, "GIF"}
  defp spoiler_thumbnail_format(_extension), do: {:error, :upload_failed}

  defp spoiler_thumbnail_input_args(destination, ".gif"),
    do: [destination, "-coalesce", "-delete", "1--1"]

  defp spoiler_thumbnail_input_args(destination, _extension), do: [first_frame_path(destination)]

  defp spoiler_thumbnail_quality_args(extension, config)
       when extension in [".jpg", ".jpeg"] do
    quality = positive_integer(Map.get(config, :thumbnail_jpeg_quality), 85) |> min(100)
    ["-quality", Integer.to_string(quality)]
  end

  defp spoiler_thumbnail_quality_args(_extension, _config), do: []

  defp maybe_compress_jpeg_thumbnail(destination, config) do
    case String.downcase(Path.extname(destination)) do
      ext when ext in [".jpg", ".jpeg"] ->
        quality = positive_integer(Map.get(config, :thumbnail_jpeg_quality), 85) |> min(100)

        case Command.run(
               "mogrify",
               ["-strip", "-quality", Integer.to_string(quality), destination],
               stderr_to_stdout: true
             ) do
          {_output, 0} -> :ok
          _ -> {:error, :upload_failed}
        end

      _ ->
        :ok
    end
  end

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value, default), do: default

  defp thumbnail_extension(metadata, config) do
    cond do
      video_extension?(metadata.ext) ->
        ".jpg"

      metadata.ext in [".jpg", ".jpeg"] ->
        ".jpg"

      metadata.ext == ".png" ->
        ".png"

      metadata.ext == ".gif" ->
        gif_thumbnail_extension(config)

      true ->
        ".png"
    end
  end

  defp gif_thumbnail_extension(config) do
    case Map.get(config, :thumb_ext, "") do
      "" -> ".gif"
      "gif" -> ".gif"
      ".gif" -> ".gif"
      "jpg" -> ".jpg"
      ".jpg" -> ".jpg"
      "jpeg" -> ".jpg"
      ".jpeg" -> ".jpg"
      "png" -> ".png"
      ".png" -> ".png"
      _ -> ".png"
    end
  end

  defp video_metadata(path, ext, config) do
    ffprobe = get_in(config, [:webm, :ffprobe_path]) || "ffprobe"

    case Command.run(
           ffprobe,
           [
             "-v",
             "quiet",
             "-codec_whitelist",
             codec_whitelist(ext),
             "-print_format",
             "json",
             "-show_format",
             "-show_streams",
             path
           ],
           stderr_to_stdout: true
         ) do
      {output, 0} ->
        with {:ok, data} <- Jason.decode(output),
             :ok <- validate_video_metadata(data, ext, config),
             %{"width" => width, "height" => height} = stream <- primary_video_stream(data) do
          {:ok, %{width: width, height: height, duration: video_duration(data), stream: stream}}
        else
          _ -> {:error, :invalid_video}
        end

      _ ->
        {:error, :invalid_video}
    end
  end

  defp primary_video_stream(%{"streams" => streams}) when is_list(streams) do
    Enum.find(streams, fn stream -> Map.get(stream, "codec_type") == "video" end)
  end

  defp primary_video_stream(_), do: nil

  defp audio_streams(%{"streams" => streams}) when is_list(streams) do
    Enum.filter(streams, fn stream -> Map.get(stream, "codec_type") == "audio" end)
  end

  defp audio_streams(_), do: []

  defp video_duration(%{"format" => %{"duration" => duration}}) when is_binary(duration) do
    case Float.parse(duration) do
      {value, _} -> value
      :error -> 0.0
    end
  end

  defp video_duration(_), do: 0.0

  @doc false
  def video_allowed_for_upload?(data, ext, config) do
    with %{"format" => format} <- data,
         %{"format_name" => format_name} <- format,
         %{"codec_name" => codec} <- primary_video_stream(data),
         :ok <- validate_video_format(ext, format_name, codec),
         :ok <- validate_video_audio(data, ext, config),
         :ok <- validate_video_duration(data, config) do
      :ok
    else
      _ -> {:error, :invalid_video}
    end
  end

  defp validate_video_metadata(data, ext, config),
    do: video_allowed_for_upload?(data, ext, config)

  # A failed probe leaves dimensions unset. Do not allow thumbnail generation
  # to turn an unsupported stream or disallowed soundtrack into an accepted post.
  defp validate_video_probe(%{ext: ext, image_width: w, image_height: h})
       when ext in @video_extensions do
    if is_integer(w) and w > 0 and is_integer(h) and h > 0,
      do: :ok,
      else: {:error, :invalid_video}
  end

  defp validate_video_probe(_), do: :ok

  defp validate_video_format("." <> container = ext, format_name, codec)
       when is_binary(format_name) do
    if container in String.split(format_name, ",") and codec in Map.get(@video_codecs, ext, []),
      do: :ok,
      else: {:error, :invalid_video}
  end

  defp validate_video_format(_, _, _), do: {:error, :invalid_video}

  defp validate_video_audio(data, ext, config) do
    audio_codecs = audio_streams(data) |> Enum.map(&Map.get(&1, "codec_name"))

    allowed_codecs = Map.get(@audio_codecs, ext, [])

    cond do
      audio_codecs == [] -> :ok
      not get_in(config, [:webm, :allow_audio]) -> {:error, :invalid_video}
      Enum.all?(audio_codecs, &(&1 in allowed_codecs)) -> :ok
      true -> {:error, :invalid_video}
    end
  end

  defp validate_video_duration(data, config) do
    max_length = get_in(config, [:webm, :max_length]) || 120

    if video_duration(data) <= max_length do
      :ok
    else
      {:error, :invalid_video}
    end
  end

  defp generate_video_thumbnail(source, destination, config, metadata, op?) do
    ffmpeg = get_in(config, [:webm, :ffmpeg_path]) || "ffmpeg"
    {width, height} = thumbnail_dimensions_for_video(metadata, config, op?)
    midpoint = max(floor(Map.get(metadata, :duration, 0.0) / 2), 0)

    args = [
      "-y",
      "-strict",
      "-2",
      "-ss",
      Integer.to_string(midpoint),
      "-codec_whitelist",
      codec_whitelist(metadata.ext),
      "-i",
      source,
      "-v",
      "quiet",
      "-an",
      "-vframes",
      "1",
      "-f",
      "mjpeg",
      "-vf",
      "scale=#{width}:#{height}",
      destination
    ]

    case Command.run(ffmpeg, args, stderr_to_stdout: true) do
      {_output, 0} ->
        if File.exists?(destination),
          do: :ok,
          else: generate_video_thumbnail_from_start(source, destination, config, metadata, op?)

      _ ->
        generate_video_thumbnail_from_start(source, destination, config, metadata, op?)
    end
  end

  defp generate_video_thumbnail_from_start(source, destination, config, metadata, op?) do
    ffmpeg = get_in(config, [:webm, :ffmpeg_path]) || "ffmpeg"
    {width, height} = thumbnail_dimensions_for_video(metadata, config, op?)

    case Command.run(
           ffmpeg,
           [
             "-y",
             "-strict",
             "-2",
             "-ss",
             "0",
             "-codec_whitelist",
             codec_whitelist(metadata.ext),
             "-i",
             source,
             "-v",
             "quiet",
             "-an",
             "-vframes",
             "1",
             "-f",
             "mjpeg",
             "-vf",
             "scale=#{width}:#{height}",
             destination
           ],
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        if File.exists?(destination), do: :ok, else: {:error, :upload_failed}

      _ ->
        {:error, :upload_failed}
    end
  end

  defp codec_whitelist(ext), do: Map.fetch!(@codec_whitelists, ext)

  defp thumbnail_dimensions_for_video(metadata, config, op?) do
    max_width = if op?, do: config.thumb_op_width, else: config.thumb_width
    max_height = if op?, do: config.thumb_op_height, else: config.thumb_height

    case fit_dimensions(
           media_dimension(metadata, :image_width, :width),
           media_dimension(metadata, :image_height, :height),
           max_width,
           max_height
         ) do
      {width, height} -> {width, height}
      nil -> {max_width, max_height}
    end
  end

  defp media_dimension(metadata, primary_key, fallback_key) when is_map(metadata) do
    Map.get(metadata, primary_key) ||
      Map.get(metadata, fallback_key) ||
      Map.get(metadata, Atom.to_string(primary_key)) ||
      Map.get(metadata, Atom.to_string(fallback_key))
  end

  defp media_dimension(_metadata, _primary_key, _fallback_key), do: nil

  defp fit_dimensions(nil, _height, _max_width, _max_height), do: nil
  defp fit_dimensions(_width, nil, _max_width, _max_height), do: nil

  defp fit_dimensions(width, height, max_width, max_height)
       when is_integer(width) and is_integer(height) and width > 0 and height > 0 do
    scale = min(max_width / width, max_height / height)
    scale = if scale > 1.0, do: 1.0, else: scale
    {max(trunc(width * scale), 1), max(trunc(height * scale), 1)}
  end

  defp normalized_media_extension(ext, file_type) when is_binary(ext) and is_binary(file_type) do
    case canonical_extension_for_file_type(file_type) do
      canonical when canonical in @image_extensions and ext in @image_extensions -> canonical
      _ -> ext
    end
  end

  defp normalized_media_extension(ext, _file_type), do: ext

  defp canonical_extension_for_file_type("image/jpeg"), do: ".jpg"
  defp canonical_extension_for_file_type("image/png"), do: ".png"
  defp canonical_extension_for_file_type("image/gif"), do: ".gif"
  defp canonical_extension_for_file_type("image/bmp"), do: ".bmp"
  defp canonical_extension_for_file_type("image/x-ms-bmp"), do: ".bmp"
  defp canonical_extension_for_file_type("image/webp"), do: ".webp"
  defp canonical_extension_for_file_type("image/avif"), do: ".avif"
  defp canonical_extension_for_file_type("image/heic"), do: ".heic"
  defp canonical_extension_for_file_type("image/heif"), do: ".heic"
  defp canonical_extension_for_file_type(_file_type), do: nil

  defp normalized_filename(filename, _config) do
    original_ext = Path.extname(filename)

    ext =
      filename
      |> Path.extname()
      |> String.downcase()

    max_length = 256

    base =
      filename
      |> Path.basename(original_ext)
      |> String.trim()
      |> String.replace(~r/[[:cntrl:]]+/u, "")
      |> String.replace(~r/[^A-Za-z0-9._ -]+/u, "_")
      |> String.trim("_")
      |> case do
        "" -> "file"
        sanitized -> sanitized
      end
      |> String.slice(0, max_length)

    base <> ext
  end

  defp normalized_input_filename(filename) do
    filename
    |> to_string()
    |> String.trim()
    |> case do
      "" -> "file"
      trimmed -> trimmed
    end
  end
end
