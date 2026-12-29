defmodule EirinchanWeb.ThreadHTML do
  use EirinchanWeb, :html

  alias Eirinchan.Posts
  alias EirinchanWeb.PostView

  def captcha_enabled?(config, browser_challenge? \\ false),
    do: browser_challenge? or (not is_binary(config.captcha[:dynamic]) and Posts.captcha_required?(config, false))

  def quote_links(%{summary: summary, board: board, config: config}) do
    posts = [summary.thread | summary.replies]
    PostView.quote_links(posts, board, config)
  end

  embed_templates "thread_html/*"
end
