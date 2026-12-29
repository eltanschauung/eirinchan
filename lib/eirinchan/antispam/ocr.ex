defmodule Eirinchan.Antispam.OCR do
  @moduledoc "Optional OCR on validated, staged images. Never interpret a configuration value as a shell command."
  alias Eirinchan.Command

  @mono "convert -monochrome %s -"

  def valid?(options) do
    Map.get(options, :tesseract_preprocess_command, @mono) in [@mono, "", false, nil] and
      match?({:ok, _}, params(Map.get(options, :tesseract_params, "")))
  end

  defp params(value) when is_binary(value) do
    args = String.split(value)
    if arguments?(args), do: {:ok, args}, else: :error
  end

  defp params(_), do: :error
  defp arguments?([]), do: true

  defp arguments?(["-l", lang | rest]),
    do: Regex.match?(~r/\A[a-zA-Z0-9_+]+\z/, lang) and arguments?(rest)

  defp arguments?([flag, n | rest]) when flag in ["--psm", "--oem", "--dpi"],
    do: Regex.match?(~r/\A[0-9]{1,4}\z/, n) and arguments?(rest)

  defp arguments?(_), do: false

  def text(attrs, config) do
    for %{metadata: %{file_type: "image/" <> _} = file} <- attrs["__upload_entries__"] || [],
        file[:spoiler] != true,
        is_binary(file[:staged_path]),
        result = recognize(file, config),
        result != "",
        do: result
  end

  defp recognize(file, config) do
    path =
      if file.image_width > 500 or file.image_height > 500,
        do: file.staged_thumb_path,
        else: file.staged_path

    mono = path <> ".ocr.png"

    try do
      with {:ok, args} <- params(config.tesseract_params),
           {:ok, source} <- preprocess(config.tesseract_preprocess_command, path, mono),
           {text, 0} <-
             Command.run("tesseract", [source, "stdout" | args], max_output_bytes: 16384),
           true <- String.valid?(text) do
        String.trim(text)
      else
        _ -> ""
      end
    after
      if config.tesseract_preprocess_command == @mono, do: File.rm(mono)
    end
  end

  defp preprocess(@mono, path, mono) do
    with {_, 0} <-
           Command.run("convert", [path <> "[0]", "-monochrome", mono], stderr_to_stdout: true),
         do: {:ok, mono}
  end

  defp preprocess(_, path, _), do: {:ok, path}
end
