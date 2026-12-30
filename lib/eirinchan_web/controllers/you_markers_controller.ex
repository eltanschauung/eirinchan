defmodule EirinchanWeb.YouMarkersController do
  use EirinchanWeb, :controller

  alias Eirinchan.Boards
  alias Eirinchan.Settings
  alias EirinchanWeb.ShowYous

  @max_post_ids 500

  def show(conn, %{"board" => board_uri} = params) do
    case Boards.get_board_by_uri(board_uri) do
      nil ->
        send_resp(conn, :not_found, "Board not found")

      board ->
        post_ids =
          params
          |> Map.get("post_ids", [])
          |> normalize_post_ids(max_post_ids())

        owned_post_ids =
          conn
          |> ShowYous.owned_public_ids(board, post_ids)
          |> MapSet.to_list()
          |> Enum.sort()

        json(conn, %{enabled: ShowYous.enabled?(conn), post_ids: owned_post_ids})
    end
  end

  defp normalize_post_ids(post_ids, limit) when is_list(post_ids) do
    post_ids
    |> Stream.map(&post_id/1)
    |> Stream.reject(&is_nil/1)
    |> Stream.uniq()
    |> Enum.take(limit)
    |> Enum.filter(&(&1 in 1..2_147_483_647))
  end

  defp normalize_post_ids(_post_ids, _limit), do: []

  defp post_id(value) when is_integer(value), do: value

  defp post_id(value) when is_binary(value) and byte_size(value) <= 20 do
    case Integer.parse(value) do
      {parsed, ""} -> parsed
      _ -> nil
    end
  end

  defp post_id(_), do: nil

  defp max_post_ids do
    case Map.get(Settings.effective_instance_config(), :you_markers_max_post_ids, @max_post_ids) do
      value when is_integer(value) and value > 0 -> min(value, 5_000)
      _other -> @max_post_ids
    end
  end
end
