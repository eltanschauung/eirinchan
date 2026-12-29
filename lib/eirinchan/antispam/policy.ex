defmodule Eirinchan.Antispam.Policy do
  @moduledoc "Builds the ordered Vichan rules from the effective instance and board settings."

  def defaults(config) do
    [
      rate(["ip"], config.flood_time, config.flood_ip_count, "ip_subnet"),
      rate(["ip", "body"], config.flood_time_ip, 1, nil, %{"!body" => "/^$/"}),
      rate(["body"], config.flood_time_same, 1),
      check("check_thread_limit", config.max_threads_per_hour, "too_many_threads")
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(fn rule ->
      if is_binary(config.error.flood) and rule.condition["flood-match"] != nil,
        do: Map.put(rule, :message, config.error.flood),
        else: rule
    end)
  end

  def rules(config, activity \\ "post") do
    filters = List.wrap(config.filters || defaults(config))
    # Keep the old IP, browser, client, global precedence for generated rules.
    {ip, tail} = Enum.split_while(filters, &match?(%{signal: "ip_subnet"}, &1))

    case config.guard_filters do
      nil ->
        content =
          if activity == "post",
            do: [
              check("country_url_only", config.block_country_url_only && config.user_flag),
              check("max_links", config.markup_urls && config.max_links, "toomanylinks"),
              check("max_cites", config.max_cites, "toomanycites"),
              check("max_cross", config.max_cross, "toomanycross")
            ],
            else: []

        rates = [
          rate(
            ["browser"],
            config.flood_time_browser || config.flood_time,
            config.flood_browser_count,
            "browser_ref"
          ),
          rate(
            ["client"],
            config.flood_time_client || config.flood_time,
            config.flood_client_count,
            "client_key"
          ),
          rate([], config.flood_global_window, config.flood_global_count, "global")
        ]

        Enum.reject(content ++ ip ++ rates ++ tail, &is_nil/1)

      extra ->
        List.wrap(extra) ++ filters
    end
  end

  defp check(name, enabled, reason \\ "antispam") do
    if enabled == true or (is_integer(enabled) and enabled > 0),
      do: %{condition: %{"custom" => name}, action: "reject", reason: reason}
  end

  defp rate(fields, seconds, count, signal \\ nil, extra \\ %{}) do
    if is_integer(seconds) and seconds > 0 and is_integer(count) and count > 0 do
      condition =
        Map.merge(extra, %{
          "flood-match" => fields,
          "flood-time" => seconds,
          "flood-count" => count
        })

      rule = %{condition: condition, action: "reject", reason: "antispam"}
      if signal, do: Map.put(rule, :signal, signal), else: rule
    end
  end

  def describe(config) do
    settings = Map.take(config, ~w(board_locked anti_bump_flood use_dnsbl proxy_check proxy_save
      max_links max_cites max_cross max_threads_per_hour block_country_url_only
      duplicate_file_mode duplicate_thread_window_hours duplicate_post_window_minutes
      tesseract_ocr robot_enable robot_strip_repeating robot_mute robot_mute_hour robot_mute_multiplier
      flood_time flood_ip_count flood_time_ip flood_time_same flood_time_browser flood_browser_count
      flood_time_client flood_client_count flood_global_window flood_global_count flood_cache
      antispam_retention_seconds browser_abuse_challenge_seconds)a)

    summary =
      Map.merge(settings, %{
        mod: Map.take(config.mod, [:bypass_filters, :flood, :postunoriginal]),
        captcha: Map.take(config.captcha, [:enabled, :provider, :mode]),
        question: is_binary(config.antispam_question),
        wordfilter_count: length(List.wrap(config.wordfilters)),
        dnsbl_count: length(List.wrap(config.dnsbl)),
        flood_retention_seconds: retention(config)
      })

    entries =
      Enum.map(rules(config), fn rule ->
        rule
        |> string_keys()
        |> Map.drop(["signal"])
        |> Map.update("condition", %{}, fn conditions ->
          Map.new(conditions, fn {k, v} ->
            {k, if(String.trim_leading(k, "!") == "password", do: "[redacted]", else: v)}
          end)
        end)
      end)

    %{rules: Jason.encode!(entries, pretty: true), settings: Jason.encode!(summary, pretty: true)}
  end

  def retention(config) do
    case Map.get(config, :flood_cache) do
      -1 ->
        rules(config)
        |> Enum.map(fn rule ->
          condition = string_keys(rule)["condition"] || %{}
          condition["flood-time"] || condition["!flood-time"] || 0
        end)
        |> Enum.filter(&is_integer/1)
        |> Enum.max(fn -> 0 end)

      seconds when is_integer(seconds) and seconds >= 0 ->
        seconds

      _ ->
        max(Map.get(config, :antispam_retention_seconds, 172_800), 0)
    end
  end

  def string_keys(value) when is_map(value) do
    Map.new(value, fn {key, val} ->
      key = key |> to_string() |> String.downcase()

      key =
        if key in ~w(flood_match flood_count flood_time),
          do: String.replace(key, "_", "-"),
          else: key

      {key, string_keys(val)}
    end)
  end

  def string_keys(value), do: value
end
