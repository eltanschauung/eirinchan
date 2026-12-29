defmodule Eirinchan.Uploads.PdfTest do
  use ExUnit.Case, async: false
  alias Eirinchan.Uploads

  setup do
    path = Path.join(Eirinchan.Scratch.directory(), "upload")

    %{
      upload: %Plug.Upload{path: path, filename: "paper.PDF", content_type: "application/pdf"},
      config: Eirinchan.Runtime.Config.compose()
    }
  end

  test "static document survives staging byte for byte", %{upload: upload, config: config} do
    bytes = document("")
    File.write!(upload.path, bytes)
    assert {:ok, metadata} = Uploads.prepare(upload, config)

    try do
      assert metadata.file_type == "application/pdf"
      assert File.read!(metadata.staged_path) == bytes
      icon = Application.app_dir(:eirinchan, "priv/static/static/pdf.png")
      assert File.read!(metadata.staged_thumb_path) == File.read!(icon)
      assert {:ok, %{width: 200, height: 200}} = Uploads.Thumbnail.image_metadata(icon)
    after
      Uploads.cleanup_prepared(metadata)
    end
  end

  test "rejects misleading names at preflight and MIME mismatches", %{
    upload: upload,
    config: config
  } do
    File.write!(upload.path, "plain text")
    assert {:error, :invalid_file_type} = Uploads.preflight_upload(upload, config)
    File.write!(upload.path, document(""))

    assert {:error, :invalid_file_type} =
             Uploads.preflight_upload(%{upload | filename: "wrong.mp3"}, config)

    refute Uploads.compatible_with_extension?(".pdf", "text/plain")
    refute Uploads.compatible_with_extension?(".mp3", "application/pdf")
  end

  test "rejects structural errors, trailing data and active features", %{
    upload: upload,
    config: config
  } do
    for bytes <- [
          "%PDF-1.7\nstartxref\n0\n%%EOF\n",
          document("") <> "junk",
          document("/OpenAction [3 0 R /Fit]"),
          document("/Names << /EmbeddedFiles << /Names [] >> >>"),
          document("/AcroForm << /XFA [] >>")
        ] do
      File.write!(upload.path, bytes)
      assert {:error, :invalid_file_type} = Uploads.prepare(upload, config)
    end
  end

  test "inspects compressed dictionaries and refuses encrypted files", %{
    upload: upload,
    config: config
  } do
    source = upload.path <> ".source"
    File.write!(source, document("/OpenAction [3 0 R /Fit]"))
    {_, 0} = System.cmd("qpdf", ["--object-streams=generate", source, upload.path])
    assert {:error, :invalid_file_type} = Uploads.prepare(upload, config)
    File.write!(source, document(""))
    {_, 0} = System.cmd("qpdf", ["--encrypt", "", "fixture", "256", "--", source, upload.path])
    assert {:error, :invalid_file_type} = Uploads.prepare(upload, config)
  end

  defp document(extra) do
    objects = [
      "<< /Type /Catalog /Pages 2 0 R #{extra} >>",
      "<< /Type /Pages /Count 1 /Kids [3 0 R] >>",
      "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 100 100] >>"
    ]

    {body, offsets} =
      Enum.with_index(objects, 1)
      |> Enum.reduce({"%PDF-1.7\n", ""}, fn {object, i}, {body, offsets} ->
        offset = byte_size(body) |> to_string() |> String.pad_leading(10, "0")
        {body <> "#{i} 0 obj\n#{object}\nendobj\n", offsets <> "#{offset} 00000 n \n"}
      end)

    body <>
      "xref\n0 4\n0000000000 65535 f \n" <>
      offsets <>
      "trailer\n<< /Size 4 /Root 1 0 R >>\nstartxref\n#{byte_size(body)}\n%%EOF\n"
  end
end
