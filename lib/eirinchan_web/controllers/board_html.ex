defmodule EirinchanWeb.BoardHTML do
  use EirinchanWeb, :html

  alias Eirinchan.Posts
  alias EirinchanWeb.PostView

  def captcha_enabled?(config, browser_challenge? \\ false),
    do: browser_challenge? or (not is_binary(config.captcha[:dynamic]) and Posts.captcha_required?(config, true))

  def reply_captcha_enabled?(config, browser_challenge? \\ false),
    do: browser_challenge? or (not is_binary(config.captcha[:dynamic]) and Posts.captcha_required?(config, false))

  def quote_links(%{page_data: page_data, board: board, config: config}) do
    posts = Enum.flat_map(page_data.threads, fn summary -> [summary.thread | summary.replies] end)
    PostView.quote_links(posts, board, config)
  end

  embed_templates "board_html/*"
end
