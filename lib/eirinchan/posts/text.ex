defmodule Eirinchan.Posts.Text do
  @moduledoc false
  alias Eirinchan.EmojiShortcodes

  def normalize(attrs, config) do
    attrs
    |> maybe_strip_combining_chars(config)
    |> EmojiShortcodes.replace_body(config)
    |> Map.update("body", nil, &normalize_body(&1, config))
  end

  defp maybe_strip_combining_chars(attrs, %{strip_combining_chars: true}) do
    Enum.reduce(["name", "email", "subject", "body"], attrs, fn field, acc ->
      Map.update(acc, field, nil, fn
        nil -> nil
        value -> String.replace(value, ~r/\p{M}+/u, "")
      end)
    end)
  end

  defp maybe_strip_combining_chars(attrs, _config), do: attrs

  defp normalize_body(nil, _config), do: nil

  defp normalize_body(body, config) do
    body
    |> apply_wordfilters(config)
    |> String.replace("<tinyboard", "&lt;tinyboard")
    |> String.replace("</tinyboard>", "&lt;/tinyboard&gt;")
  end

  defp apply_wordfilters(body, %{wordfilters: filters}) when is_list(filters) do
    Enum.reduce(filters, body, fn filter, text ->
      case rule(filter) do
        {pattern, replacement, regex?} when is_binary(pattern) and is_binary(replacement) ->
          if regex? in [true, "true", "1", 1, "yes", "on"] do
            case Eirinchan.Antispam.Filter.compile(pattern) do
              {:ok, regex} ->
                replacement =
                  Regex.replace(~r/\$(\d+)/, replacement, fn _, n -> "\\g{" <> n <> "}" end)

                Regex.replace(regex, text, replacement)

              _ ->
                text
            end
          else
            Regex.replace(Regex.compile!(Regex.escape(pattern), "iu"), text, fn _ ->
              replacement
            end)
          end

        _ ->
          text
      end
    end)
  end

  defp apply_wordfilters(body, _config), do: body

  defp rule({pattern, replacement}), do: {pattern, replacement, false}
  defp rule({_, _, _} = rule), do: rule
  defp rule([pattern, replacement]), do: {pattern, replacement, false}
  defp rule([pattern, replacement, regex?]), do: {pattern, replacement, regex?}

  defp rule(%{"pattern" => pattern, "replacement" => replacement} = rule),
    do: {pattern, replacement, rule["regex"]}

  defp rule(%{pattern: pattern, replacement: replacement} = rule),
    do: {pattern, replacement, rule[:regex]}

  defp rule(_), do: nil
end
