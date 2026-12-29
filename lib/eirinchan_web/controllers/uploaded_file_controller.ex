defmodule EirinchanWeb.UploadedFileController do
  use EirinchanWeb, :controller

  alias Eirinchan.Uploads
  alias EirinchanWeb.CacheControl

  @thumbnail_extensions ~w(.png .jpg .jpeg .gif .bmp .webp .avif .jxl)
  @inline_source_extensions ~w(.png .jpg .jpeg .gif .bmp .webp .avif .jxl .webm .mp4 .mp3 .ogg .flac .wav .txt)

  def show(conn, %{"board" => board, "filename" => filename}) do
    send_asset(conn, board, "src", filename)
  end

  def show_thumb(conn, %{"board" => board, "filename" => filename}) do
    send_asset(conn, board, "thumb", filename)
  end

  defp send_asset(conn, board, bucket, filename) do
    root = Uploads.board_root()

    with true <- Regex.match?(~r/\A[a-zA-Z0-9_]{1,32}\z/, board),
         true <- safe_filename?(filename),
         board_dir = Path.join(root, board),
         {:ok, %{type: :directory}} <- File.lstat(board_dir),
         bucket_dir = Path.join(board_dir, bucket),
         {:ok, %{type: :directory}} <- File.lstat(bucket_dir),
         path = Path.join(bucket_dir, filename),
         {:ok, %{type: :regular, size: size}} <- File.lstat(path) do
      conn
      |> put_resp_header("cache-control", CacheControl.cache_control_for_upload_bucket(bucket))
      |> put_resp_header("accept-ranges", "bytes")
      |> put_resp_header(
        "content-security-policy",
        "sandbox; default-src 'none'; img-src 'self' data:; media-src 'self' blob:; frame-ancestors 'self'; base-uri 'none'; form-action 'none'"
      )
      |> put_resp_header("referrer-policy", "no-referrer")
      |> put_upload_delivery_headers(bucket, filename, path)
      |> maybe_send_ranged_file(path, size)
    else
      _ -> send_resp(conn, :not_found, "File not found")
    end
  end

  defp safe_filename?(name) do
    name not in ["", ".", ".."] and byte_size(name) <= 255 and
      not String.contains?(name, ["/", "\\", <<0>>])
  end

  defp put_upload_delivery_headers(conn, bucket, filename, path) do
    extensions = if bucket == "thumb", do: @thumbnail_extensions, else: @inline_source_extensions

    if String.downcase(Path.extname(path)) in extensions do
      put_resp_content_type(conn, content_type_for_path(path))
    else
      encoded_filename = URI.encode(filename, &URI.char_unreserved?/1)

      conn
      |> put_resp_content_type("application/octet-stream")
      |> put_resp_header(
        "content-disposition",
        "attachment; filename*=UTF-8''#{encoded_filename}"
      )
    end
  end

  defp content_type_for_path(path) do
    case path |> Path.extname() |> String.downcase() do
      ".ogg" -> "audio/ogg"
      _ -> MIME.from_path(path)
    end
  end

  defp maybe_send_ranged_file(conn, path, size) do
    case get_req_header(conn, "range") do
      [range_header | _] ->
        case parse_single_byte_range(range_header, size) do
          {:ok, first, last} ->
            length = last - first + 1

            conn
            |> put_resp_header("content-range", "bytes #{first}-#{last}/#{size}")
            |> put_resp_header("content-length", Integer.to_string(length))
            |> send_file(206, path, first, length)

          :error ->
            conn
            |> put_resp_header("content-range", "bytes */#{size}")
            |> send_resp(416, "")
        end

      _ ->
        send_file(conn, 200, path)
    end
  end

  defp parse_single_byte_range("bytes=" <> rest, size) when byte_size(rest) <= 64 and size > 0 do
    case String.split(rest, ",", parts: 2) do
      [single] -> parse_single_range_spec(String.trim(single), size)
      _ -> :error
    end
  end

  defp parse_single_byte_range(_, _size), do: :error

  defp parse_single_range_spec("-" <> suffix_text, size) do
    with {suffix, ""} <- Integer.parse(suffix_text),
         true <- suffix > 0 do
      length = min(suffix, size)
      first = size - length
      {:ok, first, size - 1}
    else
      _ -> :error
    end
  end

  defp parse_single_range_spec(spec, size) do
    case String.split(spec, "-", parts: 2) do
      [start_text, ""] ->
        with {start_offset, ""} <- Integer.parse(start_text),
             true <- start_offset >= 0 and start_offset < size do
          {:ok, start_offset, size - 1}
        else
          _ -> :error
        end

      [start_text, end_text] ->
        with {start_offset, ""} <- Integer.parse(start_text),
             {end_offset, ""} <- Integer.parse(end_text),
             true <- start_offset >= 0 and end_offset >= start_offset and start_offset < size do
          {:ok, start_offset, min(end_offset, size - 1)}
        else
          _ -> :error
        end

      _ ->
        :error
    end
  end
end
