defmodule Eirinchan.Uploads.Storage do
  @moduledoc false
  alias Eirinchan.Posts.Post
  alias Eirinchan.Uploads.Thumbnail

  def move_to_destination(source, destination) do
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

  def unique_timestamp_base_name(board, post, config, ext, suffix) do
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

    img_path = Path.join([Application.fetch_env!(:eirinchan, :build_output_root), board.uri, config.dir.img, "#{base}#{ext}"])

    thumb_ext =
      Thumbnail.thumbnail_extension(
        %{
          ext: ext,
          file_type: ext |> MIME.type() |> to_string()
        },
        config
      )

    thumb_path = Path.join([Application.fetch_env!(:eirinchan, :build_output_root), board.uri, config.dir.thumb, "#{base}s#{thumb_ext}"])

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
end
