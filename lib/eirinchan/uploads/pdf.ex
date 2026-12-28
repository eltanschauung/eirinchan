defmodule Eirinchan.Uploads.Pdf do
  @moduledoc false

  alias Eirinchan.Command

  # Inspect parsed names and dictionaries, including compressed objects.
  @blocked_keys ~w(/AA /OpenAction /JS /JavaScript /XFA /EmbeddedFiles /EF /AF /RichMediaContent /RichMediaSettings /3DD /Collection /Encrypt)
  @blocked_names ~w(/JavaScript /Launch /GoToR /GoToE /SubmitForm /ImportData /ResetForm /Rendition /Movie /Sound /RichMedia /3D /Screen /FileAttachment /EmbeddedFile /Filespec /GoTo3DView /Thread /Hide /SetOCGState /Trans)

  def header?(prefix), do: Regex.match?(~r/\A%PDF-(?:1\.[0-7]|2\.0)[\r\n]/, prefix)

  def validate(path, %{ext: ".pdf", file_type: "application/pdf", binary: prefix, file_size: size}) do
    with true <- header?(prefix),
         true <- valid_end?(path, size),
         {_, 0} <- run(path, ["--check"]),
         {json, 0} <-
           run(path, ["--json=2", "--json-key=qpdf", "--json-key=pages", "--json-key=encrypt"]),
         {:ok,
          %{
            "encrypt" => %{"encrypted" => false},
            "pages" => [_ | _],
            "qpdf" => [_, %{"trailer" => _} = objects]
          }} <- Jason.decode(json),
         true <- permitted?(objects) do
      :ok
    else
      {_, status} when status in [124, 125, 126, 127, 137] -> {:error, :upload_failed}
      _ -> {:error, :invalid_file_type}
    end
  end

  def validate(_, %{ext: ".pdf"}), do: {:error, :invalid_file_type}
  def validate(_, %{file_type: "application/pdf"}), do: {:error, :invalid_file_type}
  def validate(_, _), do: :ok

  defp valid_end?(path, size) do
    case File.open(path, [:read, :binary], fn io ->
           :file.pread(io, max(size - 1024, 0), 1024)
         end) do
      {:ok, {:ok, tail}} ->
        Regex.match?(~r/[\r\n]startxref\s+[0-9]+\s+%%EOF[ \t\r\n]*\z/, tail)

      _ ->
        false
    end
  end

  defp run(path, args) do
    Command.run(
      "prlimit",
      ["--as=536870912", "--cpu=10", "--core=0", "--", "qpdf", "--suppress-recovery"] ++
        args ++ [Path.expand(path)],
      stderr_to_stdout: true,
      max_output_bytes: 8_388_608
    )
  end

  defp permitted?(map) when is_map(map) do
    Enum.all?(map, fn
      {key, _} when key in @blocked_keys -> false
      {"/URI", "u:" <> url} -> Regex.match?(~r/\Ahttps?:\/\/[^\s\\]+\z/i, url)
      {"/URI", _} -> false
      {_, value} -> permitted?(value)
    end)
  end

  defp permitted?(values) when is_list(values), do: Enum.all?(values, &permitted?/1)
  defp permitted?(value), do: value not in @blocked_names
end
