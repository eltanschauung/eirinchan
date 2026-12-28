defmodule EirinchanWeb.ApiController do
  use EirinchanWeb, :controller

  alias Eirinchan.Api
  alias Eirinchan.Boards
  alias Eirinchan.Posts
  alias EirinchanWeb.Param

  plug EirinchanWeb.Plugs.LoadBoard when action in [:page, :catalog, :threads, :thread]
  plug :require_catalog_theme when action in [:catalog, :threads]

  def boards(conn, _params) do
    json(conn, Api.boards_json(Boards.list_boards()))
  end

  def page(conn, %{"page_num" => page_num}) do
    board = conn.assigns.current_board
    config = conn.assigns.current_board_config

    with {:ok, zero_based_page} <- Param.integer(page_num),
         true <- zero_based_page >= 0,
         {:ok, page_data} <-
           Posts.list_threads_page(board, zero_based_page + 1, config: config) do
      json(conn, Api.page_json(page_data, config))
    else
      _ -> send_resp(conn, :not_found, "Page not found")
    end
  end

  def catalog(conn, _params) do
    board = conn.assigns.current_board
    config = conn.assigns.current_board_config
    {:ok, pages} = Posts.list_page_data(board, config: config)
    json(conn, Api.catalog_json(pages, config: config))
  end

  def threads(conn, _params) do
    board = conn.assigns.current_board
    config = conn.assigns.current_board_config
    pages = Posts.list_thread_activity_pages(board, config: config)
    json(conn, Api.catalog_json(pages, threads_page: true))
  end

  def thread(conn, %{"thread_id" => thread_id}) do
    board = conn.assigns.current_board

    with {:ok, thread_id} <- Param.database_id(thread_id),
         {:ok, summary} <- Posts.get_thread_view(board, thread_id, config: conn.assigns.current_board_config) do
      json(conn, Api.thread_json(summary, conn.assigns.current_board_config))
    else
      _ -> send_resp(conn, :not_found, "Thread not found")
    end
  end

  defp require_catalog_theme(conn, _opts) do
    EirinchanWeb.Plugs.RequirePageTheme.call(conn, theme: "catalog")
  end
end
