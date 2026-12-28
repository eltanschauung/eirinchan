defmodule EirinchanWeb.PostDiagnostics do
  @moduledoc false
  import Plug.Conn, only: [get_req_header: 2]
  alias Eirinchan.{Command, EventLog}

  def log(reason, status, conn, branch) do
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

    log_post_failure_details(conn, metadata, level, branch)
  end

  defp log_post_failure_details(conn, metadata, level, branch) do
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
        branch: branch,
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
