defmodule Eirinchan.Antispam.Filter do
  @moduledoc "Declarative post predicates. No function names or code are evaluated from JSON."
  import Ecto.Query
  alias Eirinchan.Antispam.{FloodEntry, Policy}
  alias Eirinchan.Posts.UploadPreparation

  @regex ~w(name email subject body filename extension ip unshorten)
  @custom ~w(check_thread_limit country_url_only max_links max_cites max_cross)
  @fields %{
    "ip" => :ip_subnet,
    "body" => :body_hash,
    "file" => :file_hash,
    "isreply" => :is_reply,
    "board" => :board_id,
    "browser" => :browser_ref,
    "client" => :client_key
  }
  @flood ~w(flood-match flood-time flood-count)

  def validate(settings) do
    if Eirinchan.Antispam.OCR.valid?(settings) and valid_options?(settings),
      do: validate_rules(settings),
      else: {:error, :invalid_filter}
  end

  defp valid_options?(s) do
    Enum.all?(
      [:robot_enable, :robot_strip_repeating, :robot_mute, :tesseract_ocr, :proxy_check],
      fn key -> is_boolean(Map.get(s, key, false)) end
    ) and
      Map.get(s, :robot_mute_hour, 336) in 1..876_000 and
      Map.get(s, :robot_mute_multiplier, 2) in 1..1000 and
      (is_nil(s[:flood_cache]) or s[:flood_cache] in -1..2_147_483_647) and
      (s[:simple_spam] in [false, nil] or
         match?(
           %{question: q, answer: a} when is_binary(q) and (is_binary(a) or is_integer(a)),
           s[:simple_spam]
         ))
  end

  defp validate_rules(settings) do
    for key <- [:filters, :guard_filters], reduce: :ok do
      :ok ->
        rules = Map.get(settings, key, [])

        if is_nil(rules) or (is_list(rules) and Enum.all?(rules, &valid?(Policy.string_keys(&1)))),
          do: :ok,
          else: {:error, :invalid_filter}

      error ->
        error
    end
  end

  def valid?(%{"condition" => condition} = rule)
      when is_map(condition) and map_size(condition) > 0 do
    Enum.all?(
      Map.keys(rule),
      &(&1 in ~w(condition action message add_note reason expires reject all_boards signal))
    ) and
      valid_action?(rule) and is_binary(Map.get(rule, "message", "")) and
      Enum.all?(~w(reject all_boards add_note), &is_boolean(Map.get(rule, &1, false))) and
      Enum.all?(condition, fn {key, value} ->
        valid_field?(String.trim_leading(key, "!"), value)
      end)
  end

  def valid?(_), do: false

  defp valid_action?(%{"action" => "ban", "reason" => reason} = rule) do
    expires = rule["expires"]

    is_binary(reason) and String.trim(reason) != "" and
      (expires in [false, nil] or (is_integer(expires) and expires in 0..214_000_000_000))
  end

  defp valid_action?(rule), do: rule["action"] in [nil, "reject"]

  defp valid_field?(key, value) when key in @regex and is_binary(value),
    do: match?({:ok, _}, compile(value))

  defp valid_field?("custom", value), do: value in @custom

  defp valid_field?("flood-match", fields),
    do: is_list(fields) and Enum.all?(fields, &Map.has_key?(@fields, &1))

  defp valid_field?(key, value) when key in ~w(flood-count flood-time),
    do: is_integer(value) and value in 1..2_147_483_647

  defp valid_field?(key, value) when key in ~w(op has_file),
    do: value in [true, false, 1, 0, "1", "0", "true", "false"]

  defp valid_field?(key, value), do: key in ~w(trip board password filehash) and is_binary(value)

  # Expensive inputs are opt-in and prepared before acquiring the posting lock.
  def prepare(attrs, request, config) do
    conditions =
      for rule <- Policy.rules(config),
          %{"condition" => condition} when is_map(condition) <- [Policy.string_keys(rule)],
          do: condition

    request
    |> maybe_put(
      :filter_hash,
      Enum.any?(conditions, fn c ->
        Enum.any?(c, fn {k, v} ->
          String.trim_leading(k, "!") == "filehash" or
            (k in ["flood-match", "!flood-match"] and "file" in List.wrap(v))
        end)
      end),
      fn -> upload_hash(attrs) end
    )
    |> maybe_put(
      :filter_urls,
      Enum.any?(conditions, &(&1["unshorten"] || &1["!unshorten"])),
      fn ->
        Eirinchan.Antispam.Redirects.destinations(attrs["body"] || "")
      end
    )
  end

  defp maybe_put(request, key, true, fun), do: Map.put_new_lazy(request, key, fun)
  defp maybe_put(request, _, _, _), do: request

  defp upload_hash(attrs) do
    case Enum.map(UploadPreparation.uploads(attrs), fn file ->
           file.path
           |> File.stream!(65536)
           |> Enum.reduce(:crypto.hash_init(:md5), &:crypto.hash_update(&2, &1))
           |> :crypto.hash_final()
           |> Base.encode16(case: :lower)
         end) do
      [] -> nil
      [one] -> one
      many -> :crypto.hash(:md5, many) |> Base.encode16(case: :lower)
    end
  rescue
    File.Error -> nil
  end

  # On the second OCR pass only a newly matching body predicate may trigger an action.
  def matches?(condition, %{ocr: text} = post, repo, now, custom) when is_binary(text) do
    body = Map.take(condition, ["body", "!body"])
    original = Map.delete(post, :ocr)

    map_size(body) > 0 and not matches?(body, original, repo, now, custom) and
      matches?(condition, %{original | body: post.body <> "\n" <> text}, repo, now, custom)
  end

  def matches?(condition, post, repo, now, custom) do
    {flood, other} =
      Enum.split_with(condition, fn {k, _} -> String.trim_leading(k, "!") in @flood end)

    Enum.all?(other, fn {key, val} ->
      neg = String.starts_with?(key, "!")
      field?(String.trim_leading(key, "!"), val, post, custom) != neg
    end) and flood?(Map.new(flood), post, repo, now)
  end

  defp field?("custom", value, _, fun), do: fun.(value)
  defp field?("op", expected, post, _), do: post.op? == enabled?(expected)

  defp field?("has_file", expected, post, _),
    do: Enum.any?(post.names) == enabled?(expected)

  defp field?("board", v, p, _), do: p.board == v
  defp field?("filehash", v, p, _), do: p.file_hash == v
  defp field?("trip", v, p, _), do: p.attrs["tripcode"] == v
  defp field?("password", v, p, _), do: p.attrs["password"] == v

  defp field?(key, pattern, post, _) do
    values =
      case key do
        "filename" ->
          post.names

        "extension" ->
          Enum.map(
            post.names,
            &(Path.extname(&1) |> String.trim_leading(".") |> String.downcase())
          )

        "body" ->
          [post.body]

        "ip" ->
          [post.ip_subnet]

        "unshorten" ->
          post.urls

        _ ->
          [post.attrs[key]]
      end

    {:ok, regex} = compile(pattern)
    Enum.any?(values, &(is_binary(&1 || "") and Regex.match?(regex, &1 || "")))
  end

  defp enabled?(value), do: value in [true, 1, "1", "true"]

  @modifiers %{
    "i" => :caseless,
    "m" => :multiline,
    "s" => :dotall,
    "x" => :extended,
    "U" => :ungreedy,
    "D" => :dollar_endonly,
    "A" => :anchored,
    "J" => :dupnames
  }
  def compile(pattern, default_flags \\ "u") do
    case Regex.run(~r/\A([^a-zA-Z0-9\s\\])(.+)\1([a-zA-Z]*)\z/s, pattern) do
      [_, _, source, flags] ->
        options =
          for <<flag::binary-size(1) <- flags>>, reduce: [] do
            opts ->
              case flag do
                "u" -> [:unicode, :ucp | opts]
                "S" -> opts
                _ -> [@modifiers[flag] | opts]
              end
          end

        if nil in options, do: :error, else: Regex.compile(source, options)

      _ ->
        Regex.compile(pattern, default_flags)
    end
  end

  defp flood?(condition, _, _, _) when map_size(condition) == 0, do: true

  defp flood?(condition, post, repo, now) do
    fields = condition["flood-match"] || condition["!flood-match"] || []
    window = condition["flood-time"] || condition["!flood-time"]
    count = condition["flood-count"] || condition["!flood-count"] || 1
    query = from(e in FloodEntry, where: e.activity == ^post.activity)

    query =
      if window do
        cutoff = DateTime.add(now, -window, :second)
        from(e in query, where: e.inserted_at >= ^cutoff)
      else
        query
      end

    query =
      Enum.reduce(fields, query, fn key, q ->
        field_name = @fields[key]

        case Map.get(post, field_name) do
          nil -> from(e in q, where: false)
          value -> from(e in q, where: field(e, ^field_name) == ^value)
        end
      end)

    hits = repo.aggregate(from(e in query, limit: ^count), :count, :id)
    # A negated count with a positive time still requires a recent match.
    cond do
      condition["!flood-match"] || condition["!flood-time"] -> hits == 0
      condition["!flood-count"] -> hits < count and (hits > 0 or is_nil(window))
      true -> hits >= count
    end
  end
end
