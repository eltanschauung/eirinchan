defmodule EirinchanWeb.ThreadWatcherController do
  use EirinchanWeb, :controller

  alias Eirinchan.{Boards, Settings, ThreadWatcher}
  alias Eirinchan.Runtime.Config
  alias EirinchanWeb.{Param, ShowYous}

  plug :private_watcher

  defp private_watcher(conn, _opts) do
    conn = put_resp_header(conn, "cache-control", "private, no-store")

    if is_binary(conn.assigns[:browser_ref]) do
      conn
    else
      conn |> send_resp(:unprocessable_entity, "") |> halt()
    end
  end

  def create(conn, params), do: change(conn, params, :watch)
  def delete(conn, params), do: change(conn, params, :unwatch)
  def update(conn, params), do: change(conn, params, :seen)

  defp change(conn, %{"board" => uri, "thread_id" => raw} = params, action) do
    with {:ok, id} <- parse_id(raw),
         board when not is_nil(board) <- Boards.get_board_by_uri(uri),
         thread <- ThreadWatcher.public_post(board.id, id),
         {:ok, result} <-
           apply_change(action, conn.assigns.browser_ref, board, thread, id, params) do
      success(conn, Map.put(result, :thread_id, id))
    else
      {:error, :watch_limit} ->
        conn
        |> put_status(:too_many_requests)
        |> json(%{error: "watch_limit", message: "Watcher thread limit reached."})

      {:error, :invalid_seen} ->
        send_resp(conn, :unprocessable_entity, "")

      _ ->
        send_resp(conn, :not_found, "")
    end
  end

  defp apply_change(:watch, ref, board, %{thread_id: nil, id: thread}, _, _) do
    limit = Config.compose(nil, Settings.current_instance_config(), %{}).watcher_max_threads

    with {:ok, _} <-
           ThreadWatcher.watch_thread(ref, board.uri, thread, %{last_seen_post_id: thread},
             max_threads: limit
           ) do
      {:ok, %{watched: true, board: board.uri}}
    end
  end

  # A deleted thread already lost its watch through the foreign key.
  defp apply_change(:unwatch, _ref, board, nil, _, _),
    do: {:ok, %{watched: false, board: board.uri}}

  defp apply_change(:unwatch, ref, board, %{thread_id: nil, id: thread}, _, _) do
    with {:ok, _} <- ThreadWatcher.unwatch_thread(ref, board.uri, thread) do
      {:ok, %{watched: false, board: board.uri}}
    end
  end

  defp apply_change(:seen, ref, board, %{thread_id: nil, id: thread}, id, params) do
    with {:ok, seen} <- parse_id(params["last_seen_post_id"]),
         true <- seen >= id,
         post when not is_nil(post) <- ThreadWatcher.public_post(board.id, seen),
         true <- post.id == thread or post.thread_id == thread,
         {:ok, _} <- ThreadWatcher.mark_seen(ref, board.uri, thread, post.id) do
      {:ok, %{last_seen_post_id: seen}}
    else
      nil -> {:error, :not_found}
      _ -> {:error, :invalid_seen}
    end
  end

  defp apply_change(_, _, _, _, _, _), do: {:error, :not_found}

  def acknowledge_mentions(conn, %{"board" => uri, "post_ids" => posts}) when is_list(posts) do
    ids = for raw <- Enum.take(posts, 100), {:ok, id} <- [parse_id(raw)], uniq: true, do: id

    with board when not is_nil(board) <- Boards.get_board_by_uri(uri),
         true <- ids != [] and ShowYous.enabled?(conn),
         {:ok, _} <- ThreadWatcher.acknowledge_mentions(conn.assigns.browser_ref, board.uri, ids) do
      success(conn, %{})
    else
      nil -> send_resp(conn, :not_found, "")
      _ -> send_resp(conn, :unprocessable_entity, "")
    end
  end

  def acknowledge_mentions(conn, _), do: send_resp(conn, :unprocessable_entity, "")

  def clear(conn, _params) do
    {:ok, _} = ThreadWatcher.clear_watches(conn.assigns.browser_ref)
    json(conn, Map.put(ThreadWatcher.empty_snapshot().metrics, :ok, true))
  end

  defp success(conn, fields) do
    metrics = ThreadWatcher.watch_metrics(conn.assigns.browser_ref)
    json(conn, metrics |> Map.merge(fields) |> Map.put(:ok, true))
  end

  defp parse_id(value) when is_binary(value) and byte_size(value) > 10, do: :error
  defp parse_id(value), do: Param.database_id(value)
end
