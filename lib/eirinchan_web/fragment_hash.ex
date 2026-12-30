defmodule EirinchanWeb.FragmentHash do
  @moduledoc false

  @csrf_input_pattern ~r/<input[^>]*name="_csrf_token"[^>]*>/i

  def md5(view, template, assigns, opts \\ []) do
    cache_key = Keyword.get(opts, :cache_key)

    if is_nil(cache_key) do
      render_md5(view, template, assigns)
    else
      EirinchanWeb.FragmentCache.fetch_or_store(cache_key, fn ->
        render_md5(view, template, assigns)
      end)
    end
  end

  def prepare_posts(view, template, assigns, key) do
    {digest, prepared} =
      EirinchanWeb.FragmentCache.fetch_with_result(key, fn ->
        context = Map.new(assigns)
        assigns = Keyword.put(assigns, :quote_links, view.quote_links(context))
        posts = view.post_list(Map.new(assigns)) |> Phoenix.HTML.Safe.to_iodata()
        prepared = Keyword.put(assigns, :rendered_posts, {:safe, posts})
        {render_md5(view, template, prepared), prepared}
      end)

    {digest, prepared || assigns}
  end

  # Resolve ownership after computing the shared digest. Personalized
  # markers need a fresh render, even on a cold cache.
  def render_posts(assigns, render) do
    if assigns[:rendered_posts] && !(assigns.show_yous && MapSet.size(assigns.own_post_ids) > 0),
      do: assigns.rendered_posts,
      else: render.(assigns)
  end

  def term_digest(value), do: data_digest(stable_term(value))

  # Rows from the database contain no compiled regexes. Encode them directly
  # without rebuilding the entire post tree just to normalize configuration.
  def data_digest(value) do
    value
    |> :erlang.term_to_iovec([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.url_encode64(padding: false)
  end

  # OTP 28+ stores compiled regular expressions as VM references. Hash the
  # expression's meaning, so compiling the same config on the next request
  # cannot invalidate otherwise unchanged fragments.
  defp stable_term(%Regex{} = regex), do: {Regex, Regex.source(regex), Regex.opts(regex)}

  defp stable_term(value) when is_map(value),
    do: Map.new(Map.to_list(value), fn {key, item} -> {stable_term(key), stable_term(item)} end)

  defp stable_term(value) when is_list(value), do: Enum.map(value, &stable_term/1)

  defp stable_term(value) when is_tuple(value),
    do: value |> Tuple.to_list() |> Enum.map(&stable_term/1) |> List.to_tuple()

  defp stable_term(value), do: value

  defp render_md5(view, template, assigns) do
    html =
      Phoenix.Template.render_to_string(
        view,
        Atom.to_string(template),
        "html",
        Keyword.put(assigns, :fragment_md5, nil)
      )
      |> normalize()

    :md5
    |> :crypto.hash(html)
    |> Base.encode16(case: :lower)
  end

  defp normalize(html) do
    Regex.replace(@csrf_input_pattern, html, "")
  end
end
