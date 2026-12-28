defmodule Eirinchan.Stickers do
  @moduledoc """
  Runtime helpers for configurable vichan-style sticker replacements.
  """

  alias Eirinchan.Settings
  alias Eirinchan.StaticImageDimensions

  @sticker_line ~r/^\s*:(.*)$/s

  def default_entries, do: []

  def entries(config_or_settings \\ %{})

  def entries(%{stickers: entries}) when is_list(entries), do: normalize_entries(entries, [])

  # Preserve compatibility with existing instance configuration while keeping
  # the public release free of instance-specific default sticker content.
  def entries(%{whalestickers: entries}) when is_list(entries), do: normalize_entries(entries, [])

  def entries(settings) when is_map(settings) do
    entries =
      Map.get(settings, :stickers) ||
        Map.get(settings, "stickers") ||
        Map.get(settings, :whalestickers) ||
        Map.get(settings, "whalestickers") ||
        []

    normalize_entries(entries, [])
  end

  def entries(_), do: []

  def encode_for_edit do
    Settings.current_instance_config()
    |> entries()
    |> Jason.encode!(pretty: true)
  end

  def update(raw_json) when is_binary(raw_json) do
    with {:ok, decoded} <- Jason.decode(raw_json),
         true <- is_list(decoded),
         normalized <- normalize_entries(decoded, nil),
         false <- is_nil(normalized),
         :ok <-
           Settings.modify(fn config ->
             updated =
               config
               |> Map.drop([:whalestickers, "whalestickers"])
               |> Map.put(:stickers, normalized)

             {:ok, updated, :ok}
           end) do
      {:ok, normalized}
    else
      {:error, %Jason.DecodeError{}} -> {:error, :invalid_json}
      true -> {:error, :invalid_json}
      false -> {:error, :invalid_json}
      nil -> {:error, :invalid_json}
      {:error, _} = error -> error
      _ -> {:error, :invalid_json}
    end
  end

  def replace_line(line, config) when is_binary(line) do
    case sticker_match(line, config) do
      nil -> line
      %{entry: entry, rest: rest} -> sticker_html(entry, rest)
    end
  end

  def replace_line(line, _config), do: line

  def contains_sticker?(body, config) when is_binary(body) do
    body
    |> String.split("\n")
    |> Enum.any?(fn line -> sticker_match(line, config) != nil end)
  end

  def contains_sticker?(_body, _config), do: false

  defp normalize_entries(entries, fallback) when is_list(entries) do
    normalized =
      entries
      |> Enum.map(&normalize_entry/1)
      |> Enum.reject(&is_nil/1)

    cond do
      normalized != [] -> normalized
      is_list(fallback) -> fallback
      true -> nil
    end
  end

  defp normalize_entry(%{"token" => token, "file" => file} = entry),
    do:
      normalize_entry(%{
        token: token,
        file: file,
        title: entry["title"],
        append_break: entry["append_break"]
      })

  defp normalize_entry(%{token: token, file: file} = entry) do
    token = token |> to_string() |> String.trim()
    file = file |> to_string() |> String.trim() |> Path.basename()

    if token == "" or file == "" do
      nil
    else
      %{
        token: token,
        file: file,
        title: entry |> Map.get(:title, token) |> to_string() |> String.trim(),
        append_break: Map.get(entry, :append_break, false) in [true, "true", 1, "1"]
      }
    end
  end

  defp normalize_entry(_), do: nil

  defp sticker_match(line, config) do
    case Regex.run(@sticker_line, line, capture: :all_but_first) do
      [candidate] ->
        Enum.find_value(entries(config), fn entry ->
          prefix = entry.token <> ":"
          size = byte_size(prefix)

          case candidate do
            <<^prefix::binary-size(^size), rest::binary>> -> %{entry: entry, rest: rest}
            _ -> nil
          end
        end)

      nil ->
        nil
    end
  end

  defp sticker_html(entry, rest) do
    suffix = if entry.append_break, do: "<br>", else: ""
    path = "/stickers/#{entry.file}"
    title = ":#{html_escape(entry.title)}:"

    dimensions =
      case StaticImageDimensions.for_static_path(path) do
        {width, height} -> ~s( width="#{width}" height="#{height}")
        nil -> ""
      end

    ~s(<img src="#{html_escape(path)}" alt="#{title}" title="#{title}"#{dimensions} loading="eager" decoding="async">#{rest}#{suffix})
  end

  defp html_escape(value), do: Phoenix.HTML.html_escape(value) |> Phoenix.HTML.safe_to_string()
end
