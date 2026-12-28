defmodule Eirinchan.Posts.UploadPreparation do
  @moduledoc false

  alias Eirinchan.Uploads

  def uploads(attrs) when is_map(attrs), do: collect_uploads(attrs)
  def uploads(_attrs), do: []

  def has_upload?(attrs), do: uploads(attrs) != []

  def remote_upload_requested?(attrs) when is_map(attrs) do
    not is_nil(trim_to_nil(Map.get(attrs, "file_url") || Map.get(attrs, "url")))
  end

  def remote_upload_requested?(_attrs), do: false

  def prepare_uploads(attrs, config, opts \\ []) do
    uploads = collect_uploads(attrs)
    op? = Keyword.get_lazy(opts, :op?, fn -> is_nil(trim_to_nil(attrs["thread"])) end)
    options = [op?: op?, spoiler?: truthy?(attrs["spoiler"])]

    cond do
      uploads == [] and remote_upload_requested?(attrs) ->
        {:error, :upload_failed}

      uploads == [] ->
        {:ok, attrs |> Map.put("file", nil) |> Map.put("__upload_entries__", [])}

      true ->
        with {:ok, [primary | _] = entries} <- prepare_entries(uploads, config, options, []) do
          {:ok,
           attrs
           |> Map.put("file", primary.upload)
           |> Map.put("__upload_metadata__", primary.metadata)
           |> Map.put("__upload_entries__", entries)}
        end
    end
  end

  # Until the full batch is handed to Submission, we own the staged files.
  defp prepare_entries([], _, _, entries), do: {:ok, Enum.reverse(entries)}

  defp prepare_entries([upload | rest], config, options, entries) do
    result =
      try do
        Uploads.prepare(upload, config, options)
      catch
        kind, reason ->
          cleanup_entries(entries)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    case result do
      {:ok, metadata} ->
        prepare_entries(rest, config, options, [%{upload: upload, metadata: metadata} | entries])

      {:error, _} = error ->
        cleanup_entries(entries)
        error
    end
  end

  def cleanup_uploads(attrs) when is_map(attrs),
    do: cleanup_entries(Map.get(attrs, "__upload_entries__", []))

  def cleanup_uploads(_attrs), do: :ok

  defp cleanup_entries(entries) do
    Enum.each(entries, fn
      %{metadata: metadata} -> Uploads.cleanup_prepared(metadata)
      _ -> :ok
    end)
  end

  def normalize_embed(attrs, %{enable_embedding: false}) do
    {:ok, Map.put(attrs, "embed", nil)}
  end

  def normalize_embed(attrs, config) do
    case trim_to_nil(Map.get(attrs, "embed")) do
      nil ->
        {:ok, Map.put(attrs, "embed", nil)}

      embed ->
        if valid_embed?(embed, config) do
          {:ok, Map.put(attrs, "embed", embed)}
        else
          {:error, :invalid_embed}
        end
    end
  end

  defp valid_embed?(embed, config) do
    Enum.any?(List.wrap(Map.get(config, :embedding, [])), fn rule ->
      case normalize_embedding_rule(rule) do
        {:ok, regex, _html} -> Regex.match?(regex, embed)
        :error -> false
      end
    end)
  end

  defp normalize_embedding_rule([pattern, html]) when is_binary(html),
    do: compile_embedding_regex(pattern, html)

  defp normalize_embedding_rule(%{"pattern" => pattern, "html" => html}),
    do: compile_embedding_regex(pattern, html)

  defp normalize_embedding_rule(%{pattern: pattern, html: html}),
    do: compile_embedding_regex(pattern, html)

  defp normalize_embedding_rule(_rule), do: :error

  defp compile_embedding_regex(%Regex{} = regex, html), do: {:ok, regex, html}

  defp compile_embedding_regex(pattern, html) when is_binary(pattern) and is_binary(html) do
    case parse_regex(pattern) do
      {:ok, regex} -> {:ok, regex, html}
      :error -> :error
    end
  end

  defp compile_embedding_regex(_pattern, _html), do: :error

  defp parse_regex("/" <> rest) do
    with [source, modifiers] <-
           Regex.run(~r{\A/(.*)/([a-z]*)\z}s, "/" <> rest, capture: :all_but_first),
         options <- regex_options(modifiers),
         {:ok, regex} <- Regex.compile(source, options) do
      {:ok, regex}
    else
      _ -> :error
    end
  end

  defp parse_regex(_pattern), do: :error

  defp regex_options(modifiers) do
    modifiers
    |> String.graphemes()
    |> Enum.reduce("", fn
      "i", acc -> acc <> "i"
      "m", acc -> acc <> "m"
      "s", acc -> acc <> "s"
      "u", acc -> acc <> "u"
      _, acc -> acc
    end)
  end

  defp collect_uploads(attrs) do
    numbered_uploads =
      attrs
      |> Enum.filter(fn
        {<<"file", rest::binary>>, %Plug.Upload{}} when rest != "" ->
          String.match?(rest, ~r/^\d+$/)

        _ ->
          false
      end)
      |> Enum.sort_by(fn {key, _upload} ->
        key
        |> String.replace_prefix("file", "")
        |> String.to_integer()
      end)
      |> Enum.map(&elem(&1, 1))

    [
      Map.get(attrs, "file"),
      Map.get(attrs, "files"),
      Map.get(attrs, "files[]") | numbered_uploads
    ]
    |> Enum.flat_map(fn
      nil ->
        []

      %Plug.Upload{} = upload ->
        [upload]

      uploads when is_list(uploads) ->
        Enum.filter(uploads, &match?(%Plug.Upload{}, &1))

      uploads when is_map(uploads) ->
        uploads |> Map.values() |> Enum.filter(&match?(%Plug.Upload{}, &1))

      _ ->
        []
    end)
  end

  defp truthy?(value) when value in [true, "true", "1", 1, "on"], do: true
  defp truthy?(_value), do: false

  defp trim_to_nil(nil), do: nil

  defp trim_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
