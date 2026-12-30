defmodule EirinchanWeb.ShowYous do
  alias Eirinchan.PostOwnership
  alias Eirinchan.Posts.PublicIds

  @max_post_ids 500

  def max_post_ids do
    case Map.get(Eirinchan.Settings.effective_instance_config(), :you_markers_max_post_ids, @max_post_ids) do
      value when is_integer(value) and value > 0 -> min(value, 5_000)
      _other -> @max_post_ids
    end
  end

  def enabled?(conn) do
    case conn.req_cookies["show_yous"] do
      "false" -> false
      _ -> true
    end
  end

  def owned_post_ids(conn, posts) do
    if enabled?(conn) do
      case conn.assigns[:browser_ref] do
        browser_ref when is_binary(browser_ref) ->
          owned_internal_ids =
            posts
            |> Enum.map(&Map.get(&1, :id))
            |> then(&PostOwnership.owned_post_ids(browser_ref, &1))

          posts
          |> Enum.filter(&MapSet.member?(owned_internal_ids, Map.get(&1, :id)))
          |> PublicIds.public_set()

        _ ->
          MapSet.new()
      end
    else
      MapSet.new()
    end
  end

  def owned_public_ids(conn, board, public_ids) do
    if enabled?(conn) do
      case conn.assigns[:browser_ref] do
        browser_ref when is_binary(browser_ref) ->
          PostOwnership.owned_public_ids(browser_ref, board.id, public_ids)

        _ ->
          MapSet.new()
      end
    else
      MapSet.new()
    end
  end
end
