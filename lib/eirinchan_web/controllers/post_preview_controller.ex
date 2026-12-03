defmodule EirinchanWeb.PostPreviewController do
  use EirinchanWeb, :controller

  alias Eirinchan.Posts
  alias Eirinchan.Posts.Post
  alias Eirinchan.Repo
  alias EirinchanWeb.Param
  alias EirinchanWeb.PostComponents

  plug EirinchanWeb.Plugs.LoadBoard

  def show(conn, %{"post_id" => post_id}) do
    board = conn.assigns.current_board
    config = conn.assigns.current_board_config

    conn =
      conn
      |> put_resp_header("cache-control", "private, no-store")
      |> put_private(:skip_public_document_cache, true)

    with {:ok, public_id} <- Param.database_id(post_id),
         %Post{} = post <- Map.get(Posts.public_posts_map(board, [public_id]), public_id),
         %Post{board_id: board_id, thread_id: nil} = thread <- post.thread || post,
         true <- board_id == board.id do
      html(
        conn,
        PostComponents.quote_preview_html(Repo.preload(post, :extra_files), thread, board, config)
      )
    else
      _ -> send_resp(conn, :not_found, "")
    end
  end
end
