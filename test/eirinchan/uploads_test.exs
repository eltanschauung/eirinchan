defmodule Eirinchan.UploadsTest do
  use ExUnit.Case, async: true

  alias Eirinchan.Uploads
  import Eirinchan.UploadsFixtures, only: [raw_upload_fixture: 2]

  test "GIF thread uploads strip private extensions while keeping animation and timing" do
    dir = Eirinchan.Scratch.directory()
    source = Path.join(dir, "thread.gif")

    {_, 0} =
      System.cmd(
        "convert",
        ~w(-size 48x48 -delay 7 xc:red xc:green -loop 3 -set comment private-note) ++ [source]
      )

    original = File.read!(source)
    assert original =~ "private-note"
    upload = %Plug.Upload{path: source, filename: "thread.gif", content_type: "image/gif"}

    assert {:ok, meta} = Uploads.prepare(upload, Eirinchan.Runtime.Config.compose(), op?: true)
    on_exit(fn -> Uploads.cleanup_prepared(meta) end)
    refute File.read!(meta.staged_path) =~ "private-note"
    assert File.read!(source) == original
    assert {"7 7 ", 0} = System.cmd("identify", ["-format", "%T ", meta.staged_path])
    assert File.stat!(meta.staged_thumb_path).size > 0
  end

  if System.find_executable("gifsicle") && System.find_executable("prlimit") do
    test "thread GIFs exceeding the decoded pixel cache still prepare successfully" do
      dir = Eirinchan.Scratch.directory()
      pair = Path.join(dir, "pair.gif")
      source = Path.join(dir, "many.gif")
      {_, 0} = System.cmd("convert", ~w(-size 1400x900 -delay 5 xc:red xc:blue) ++ [pair])
      {_, 0} = System.cmd("gifsicle", ["-o", source | List.duplicate(pair, 80)])
      upload = %Plug.Upload{path: source, filename: "many.gif", content_type: "image/gif"}

      assert {:ok, meta} = Uploads.prepare(upload, Eirinchan.Runtime.Config.compose(), op?: true)
      on_exit(fn -> Uploads.cleanup_prepared(meta) end)
      assert {info, 0} = System.cmd("gifsicle", ["-I", meta.staged_path])
      assert info =~ "160 images"
      assert File.stat!(meta.staged_thumb_path).size > 0
    end
  end

  test "large GIF previews preserve timing, aspect ratio and frame limits" do
    dir = Eirinchan.Scratch.directory()
    source = Path.join(dir, "large.gif")
    preview = Path.join(dir, "preview.gif")
    config = %{Eirinchan.Runtime.Config.compose() | thumb_keep_animation_frames: 2}
    {_, 0} = System.cmd("convert", ~w(-delay 4 -size 60x100 xc:red xc:blue xc:green) ++ [source])

    # Simulate a large canvas without allocating it in the test suite.
    metadata = %{file_type: "image/gif", ext: ".gif", image_width: 4200, image_height: 4200}
    assert :ok = Uploads.regenerate_thumbnail(source, preview, config, metadata, false)

    assert {"150x250:4 150x250:4 ", 0} =
             System.cmd("identify", ["-ping", "-format", "%Wx%H:%T ", preview])
  end

  test "GIF previews retain animation and recover when only the first frame renders" do
    dir = Eirinchan.Scratch.directory()
    source = Path.join(dir, "animation.gif")
    preview = Path.join(dir, "preview.gif")
    config = Eirinchan.Runtime.Config.compose()
    metadata = %{file_type: "image/gif", ext: ".gif"}
    {_, 0} = System.cmd("convert", ["-size", "32x24", "xc:red", "xc:blue", source])

    assert :ok = Uploads.regenerate_thumbnail(source, preview, config, metadata, false)
    assert {"xx", 0} = System.cmd("identify", ["-format", "x", preview])

    # A second frame beyond ImageMagick's dimension limits prevents coalescing.
    bytes = File.read!(source)
    {offset, _} = :binary.matches(bytes, <<44, 0, 0, 0, 0, 32, 0, 24, 0>>) |> List.last()
    <<prefix::binary-size(^offset + 5), _::32, rest::binary>> = bytes
    original = <<prefix::binary, 0xFFFFFFFF::32, rest::binary>>
    File.write!(source, original)

    for spoiler <- [false, true] do
      meta = Map.put(metadata, :spoiler, spoiler)
      assert :ok = Uploads.regenerate_thumbnail(source, preview, config, meta, true)
      assert {"GIF", 0} = System.cmd("identify", ["-format", "%m", preview])
      assert File.read!(source) == original
    end

    File.write!(source, "GIF89a")

    assert {:error, :upload_failed} =
             Uploads.regenerate_thumbnail(source, preview, config, metadata, false)
  end

  test "reply uploads convert WebP mislabeled as JPEG through the usual PNG pipeline" do
    upload = Eirinchan.UploadsFixtures.animated_webp_upload_fixture("sample.jpg")
    on_exit(fn -> File.rm(upload.path) end)
    config = Eirinchan.Runtime.Config.compose()

    assert {:ok, metadata} = Uploads.prepare(upload, config, op?: false)
    on_exit(fn -> Uploads.cleanup_prepared(metadata) end)
    assert metadata.source_ext == ".webp"
    assert metadata.file_name == "sample.png"
    assert metadata.file_type == "image/png"
    assert File.exists?(metadata.staged_thumb_path)
  end

  test "preflight failure diagnostics do not include filenames or file contents" do
    upload = raw_upload_fixture("private-filename.png", "not an image")
    on_exit(fn -> File.rm(upload.path) end)

    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, :mime_exploit} =
                 Uploads.prepare(upload, %{allowed_ext_files: [".png"]})
      end)

    assert log =~ ~s("event":"upload.failed")
    assert log =~ ~s("stage":"preflight")
    assert log =~ ~s("format":".png")
    refute log =~ "private-filename"
    refute log =~ "not an image"
  end

  test "describe preserves spaces in original display filenames" do
    upload = raw_upload_fixture("two words.txt", "hello")
    on_exit(fn -> File.rm(upload.path) end)

    assert {:ok, %{file_name: "two words.txt"}} = Uploads.describe(upload, %{})
  end

  test "swf uploads require a flash MIME type" do
    assert Uploads.compatible_with_extension?(".swf", "application/x-shockwave-flash")
    assert Uploads.compatible_with_extension?(".swf", "application/vnd.adobe.flash.movie")
    refute Uploads.compatible_with_extension?(".swf", "text/html")
  end

  test "ogg uploads require an ogg MIME type" do
    assert Uploads.compatible_with_extension?(".ogg", "audio/ogg")
    assert Uploads.compatible_with_extension?(".ogg", "application/ogg")
    refute Uploads.compatible_with_extension?(".ogg", "text/html")
  end

  test "heic uploads require a HEIF image MIME type" do
    assert Uploads.compatible_with_extension?(".heic", "image/heic")
    assert Uploads.compatible_with_extension?(".heic", "image/heif")
    refute Uploads.compatible_with_extension?(".heic", "image/jpeg")
  end

  test "preflight validates the HEIC container signature" do
    heic = raw_upload_fixture("safe.heic", <<0, 0, 0, 28, "ftypheic", 0, 0, 0, 0, "mif1heic">>)
    disguised = raw_upload_fixture("disguised.heic", <<0xFF, 0xD8, 0xFF, 0, 0, 0, 0, 0>>)
    on_exit(fn -> File.rm(heic.path) end)
    on_exit(fn -> File.rm(disguised.path) end)

    config = %{allowed_ext_files: [".heic"], allowed_ext_files_op: nil, max_filesize: 1024}

    assert :ok = Uploads.preflight_upload(heic, config)
    assert {:error, :mime_exploit} = Uploads.preflight_upload(disguised, config)
  end

  test "preflight rejects a dangerous decoder format disguised as an allowed image" do
    upload = raw_upload_fixture("disguised.png", <<0x50, 0x43, 0x44, 0x5F, 0x49, 0x50, 0x49>>)
    on_exit(fn -> File.rm(upload.path) end)

    config = %{allowed_ext_files: [".png"], allowed_ext_files_op: nil, max_filesize: 1024}

    assert {:error, :mime_exploit} = Uploads.preflight_upload(upload, config)
  end

  test "preflight accepts signatures for configured image and video containers" do
    png = raw_upload_fixture("safe.png", <<0x89, "PNG\r\n", 0x1A, "\n", 0, 0, 0, 0>>)
    webm = raw_upload_fixture("safe.webm", <<0x1A, 0x45, 0xDF, 0xA3, 0, 0, 0, 0>>)
    on_exit(fn -> File.rm(png.path) end)
    on_exit(fn -> File.rm(webm.path) end)

    config = %{
      allowed_ext_files: [".png", ".webm"],
      allowed_ext_files_op: nil,
      max_filesize: 1024
    }

    assert :ok = Uploads.preflight_upload(png, config)
    assert :ok = Uploads.preflight_upload(webm, config)
  end

  test "preflight rejects extensions before invoking media parsers" do
    upload = raw_upload_fixture("payload.pcd", "not an allowed image")
    on_exit(fn -> File.rm(upload.path) end)

    config = %{allowed_ext_files: [".png"], allowed_ext_files_op: nil, max_filesize: 1024}

    assert {:error, :invalid_file_type} = Uploads.preflight_upload(upload, config)
  end

  test "common MP4 and WebM codecs retain container, audio and duration restrictions" do
    for {ext, format, videos, audio} <- [
          {".mp4", "mov,mp4", ~w(h264 hevc mpeg4 vp9 av1), ~w(aac mp3 opus ac3 eac3)},
          {".webm", "matroska,webm", ~w(vp8 vp9 av1), ~w(opus vorbis)}
        ],
        video <- videos,
        sound <- audio do
      data = %{
        "format" => %{"format_name" => format, "duration" => "8.0"},
        "streams" => [
          %{"codec_type" => "video", "codec_name" => video},
          %{"codec_type" => "audio", "codec_name" => sound}
        ]
      }

      config = %{webm: %{allow_audio: true, max_length: 10}}
      assert :ok = Uploads.video_allowed_for_upload?(data, ext, config)

      for restricted <- [
            put_in(config.webm.allow_audio, false),
            put_in(config.webm.max_length, 5)
          ] do
        assert {:error, :invalid_video} = Uploads.video_allowed_for_upload?(data, ext, restricted)
      end

      wrong = if ext == ".mp4", do: ".webm", else: ".mp4"
      assert {:error, :invalid_video} = Uploads.video_allowed_for_upload?(data, wrong, config)
    end
  end

  test "video upload validation accepts av1 webm streams" do
    assert :ok ==
             Uploads.video_allowed_for_upload?(
               %{
                 "format" => %{"format_name" => "matroska,webm", "duration" => "3.5"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "av1",
                     "width" => 1280,
                     "height" => 720
                   }
                 ]
               },
               ".webm",
               %{webm: %{allow_audio: true, max_length: 720}}
             )
  end

  test "video upload validation accepts opus audio when audio is allowed" do
    assert :ok ==
             Uploads.video_allowed_for_upload?(
               %{
                 "format" => %{"format_name" => "mov,mp4,m4a,3gp,3g2,mj2", "duration" => "5.0"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "av1",
                     "width" => 1920,
                     "height" => 1080
                   },
                   %{
                     "codec_type" => "audio",
                     "codec_name" => "opus"
                   }
                 ]
               },
               ".mp4",
               %{webm: %{allow_audio: true, max_length: 720}}
             )
  end

  test "video upload validation rejects codecs outside the processing allowlist" do
    assert {:error, :invalid_video} ==
             Uploads.video_allowed_for_upload?(
               %{
                 "format" => %{"format_name" => "mov,mp4", "duration" => "5.0"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "magicyuv",
                     "width" => 640,
                     "height" => 480
                   }
                 ]
               },
               ".mp4",
               %{webm: %{allow_audio: true, max_length: 720}}
             )
  end

  test "video upload validation rejects unexpected audio codecs" do
    assert {:error, :invalid_video} ==
             Uploads.video_allowed_for_upload?(
               %{
                 "format" => %{"format_name" => "mov,mp4", "duration" => "5.0"},
                 "streams" => [
                   %{
                     "codec_type" => "video",
                     "codec_name" => "h264",
                     "width" => 640,
                     "height" => 480
                   },
                   %{"codec_type" => "audio", "codec_name" => "flac"}
                 ]
               },
               ".mp4",
               %{webm: %{allow_audio: true, max_length: 720}}
             )
  end
end
