defmodule Eirinchan.VideoUploadTest do
  use ExUnit.Case, async: false
  alias Eirinchan.Runtime.Config
  alias Eirinchan.Uploads

  # Exercise the actual decoder whitelist and JPEG thumbnailer, not just ffprobe IDs.
  for {ext, encoder, audio} <- [
        {"mp4", "libx264", "aac"},
        {"mp4", "libx265", "ac3"},
        {"mp4", "mpeg4", "libmp3lame"},
        {"mp4", "libvpx-vp9", "eac3"},
        {"mp4", "libaom-av1", "libopus"},
        {"webm", "libvpx", "libvorbis"},
        {"webm", "libvpx-vp9", "libopus"},
        {"webm", "libaom-av1", "libopus"}
      ] do
    test "prepares #{ext} with #{encoder} and #{audio}" do
      dir =
        Path.join(
          System.tmp_dir!(),
          "eirinchan-video-" <> Base.url_encode64(:crypto.strong_rand_bytes(16))
        )

      File.mkdir!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)

      name = "clip." <> unquote(ext)
      path = Path.join(dir, name)
      encoder = unquote(encoder)
      opts = if encoder == "libx265", do: ["-x265-params", "pools=none:frame-threads=1"], else: []

      args =
        ~w(-nostdin -v error -f lavfi -i color=size=64x48:rate=4 -f lavfi -i anullsrc=r=48000:cl=mono -t 0.5 -threads 1 -c:v) ++
          [encoder, "-c:a", unquote(audio)] ++ opts ++ [path]

      {_, 0} = System.cmd("ffmpeg", args, stderr_to_stdout: true)
      file = %Plug.Upload{path: path, filename: name, content_type: MIME.from_path(name)}
      config = Config.compose()
      assert {:ok, prepared} = Uploads.prepare(file, config)
      on_exit(fn -> Uploads.cleanup_prepared(prepared) end)
      assert %{image_width: 64, image_height: 48} = prepared
      assert <<0xFF, 0xD8, _::binary>> = File.read!(prepared.staged_thumb_path)

      assert {:error, :invalid_video} =
               Uploads.prepare(file, put_in(config.webm.allow_audio, false))
    end
  end
end
