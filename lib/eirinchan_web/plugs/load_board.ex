defmodule EirinchanWeb.Plugs.LoadBoard do
  import Plug.Conn

  alias Eirinchan.Boards
  alias Eirinchan.Boards.{Board, BoardRecord}
  alias Eirinchan.Runtime.RequestContext
  alias EirinchanWeb.BoardRuntime
  alias EirinchanWeb.ErrorPages

  def init(opts), do: opts

  def call(conn, _opts) do
    board_uri = conn.path_params["board"] || conn.params["board"]

    record =
      case conn.private[:theme_board_record] do
        %BoardRecord{uri: ^board_uri} = board -> board
        _ when is_binary(board_uri) -> Boards.get_board_by_uri(board_uri)
        _ -> nil
      end

    if record do
      instance = Eirinchan.Settings.current_instance_config()
      # Board paths use instance templates. Only the final board configuration
      # needs a request-specific referer pattern and viewer timezone.
      base = Eirinchan.Settings.effective_instance_config()
      board = record |> BoardRecord.to_board() |> Board.with_runtime_paths(base)
      config = BoardRuntime.board_config(record, conn, instance_config: instance, runtime_board: board)

      conn
      |> assign(:runtime_context, %RequestContext{board: board, config: config})
      |> assign(:current_board, record)
      |> assign(:current_board_runtime, board)
      |> assign(:current_board_config, config)
    else
      conn |> ErrorPages.not_found() |> halt()
    end
  end
end
