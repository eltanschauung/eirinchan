defmodule EirinchanWeb.AnnouncementsTest do
  use Eirinchan.DataCase, async: false

  alias EirinchanWeb.Announcements
  alias EirinchanWeb.FragmentCache

  setup do
    FragmentCache.clear()
    :ok
  end

  test "Minecraft appears at one player and vanishes at zero" do
    config = %{
      global_message:
        "{stats.users_10minutes} active\\n" <>
          "{if minecraft_display > 0}Minecraft playercount: {minecraft_display}\\nAfter"
    }

    opts = [
      aggregate_now: 991_000,
      board_ids: [1],
      users_10minutes_fetcher: fn -> 5 end
    ]

    assert Announcements.global_message(
             config,
             opts ++ [minecraft_stats: %{player_count: 1, display: "1/101"}]
           ) ==
             "5 active\nMinecraft playercount: 1/101\nAfter"

    assert Announcements.global_message(
             config,
             opts ++ [minecraft_stats: %{player_count: 2, display: "2/101"}]
           ) ==
             "5 active\nMinecraft playercount: 2/101\nAfter"

    assert Announcements.global_message(
             config,
             opts ++ [minecraft_stats: %{player_count: 0, display: "0/101"}]
           ) ==
             "5 active\nAfter"

    assert Announcements.global_message(config, opts) == "5 active\nAfter"
  end

  test "global messages expand the threads-per-hour placeholder" do
    board = board_fixture()
    _thread = thread_fixture(board)

    assert Announcements.global_message(
             %{global_message: "TPH: {stats.threads_perhour}"},
             board: board
           ) == "TPH: 1"
  end
end
