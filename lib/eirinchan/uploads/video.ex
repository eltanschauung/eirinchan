defmodule Eirinchan.Uploads.Video do
  @moduledoc false
  alias Eirinchan.Command
  @video_extensions [".webm", ".mp4"]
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
                      ".webp" => "webp,libwebp",
                      ".gif" => "gif"
                    })

  # Accept only local inputs of the expected container type. In particular
  # probing should never open network protocols or auto-select a playlist.
  @formats %{
    ".mp4" => "mov",
    ".webm" => "matroska",
    ".avif" => "mov",
    ".webp" => "webp_pipe",
    ".gif" => "gif"
  }
  def input_options(ext) do
    [
      "-protocol_whitelist",
      "file",
      "-f",
      Map.fetch!(@formats, ext),
      "-codec_whitelist",
      codec_whitelist(ext)
    ]
  end

  def video_metadata(path, ext, config) do
    ffprobe = get_in(config, [:webm, :ffprobe_path]) || "ffprobe"

    case Command.run(
           ffprobe,
           input_options(ext) ++
             [
               "-v",
               "quiet",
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
  def validate_video_probe(%{ext: ext, image_width: w, image_height: h})
      when ext in @video_extensions do
    if is_integer(w) and w > 0 and is_integer(h) and h > 0,
      do: :ok,
      else: {:error, :invalid_video}
  end

  def validate_video_probe(_), do: :ok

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

  def generate_video_thumbnail(source, destination, config, metadata, op?) do
    ffmpeg = get_in(config, [:webm, :ffmpeg_path]) || "ffmpeg"
    {width, height} = thumbnail_dimensions_for_video(metadata, config, op?)
    midpoint = max(floor(Map.get(metadata, :duration, 0.0) / 2), 0)

    args =
      input_options(metadata.ext) ++
        [
          "-nostdin",
          "-y",
          "-strict",
          "-2",
          "-ss",
          Integer.to_string(midpoint),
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
           input_options(metadata.ext) ++
             [
               "-nostdin",
               "-y",
               "-strict",
               "-2",
               "-ss",
               "0",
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

  def codec_whitelist(ext), do: Map.fetch!(@codec_whitelists, ext)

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
end
