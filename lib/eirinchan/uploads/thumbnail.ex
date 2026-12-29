defmodule Eirinchan.Uploads.Thumbnail do
  @moduledoc false
  require Logger
  alias Eirinchan.Command
  alias Eirinchan.Uploads

  def image_metadata(path) do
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

  def generate_thumbnail(source, destination, config, metadata, op?) do
    cond do
      Uploads.image?(metadata) ->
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

      Uploads.video_extension?(metadata.ext) and get_in(config, [:webm, :use_ffmpeg]) ->
        with :ok <- Uploads.Video.generate_video_thumbnail(source, destination, config, metadata, op?),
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
      Uploads.Video.input_options(".gif") ++ ~w(-nostdin -y -v error -max_pixels 16777216 -i) ++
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

  def generate_spoiler_thumbnail(destination, config) do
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

  def spoiler_thumbnail_format(extension) when extension in [".jpg", ".jpeg"], do: {:ok, "JPEG"}
  def spoiler_thumbnail_format(".png"), do: {:ok, "PNG"}
  def spoiler_thumbnail_format(".gif"), do: {:ok, "GIF"}
  def spoiler_thumbnail_format(_extension), do: {:error, :upload_failed}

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

  def thumbnail_extension(metadata, config) do
    cond do
      Uploads.video_extension?(metadata.ext) ->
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
end
