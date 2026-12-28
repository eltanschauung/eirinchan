defmodule EirinchanWeb.BanListTest do
  use Eirinchan.DataCase, async: false

  test "scope and case-insensitive reason and board order precede pagination" do
    boards = for uri <- ["banalpha", "banbeta", "banhidden"], do: board_fixture(%{uri: uri})

    for {board, reason} <- Enum.zip(boards, ["Zebra", "ant", "aaa"]) do
      {:ok, _} =
        Eirinchan.Bans.create_ban(%{board_id: board.id, ip_subnet: "192.0.2.2", reason: reason})
    end

    for {field, expected} <- [{"board", "banalpha"}, {"reason", "banbeta"}] do
      assert {:ok, %{total_entries: 2, entries: [%{board: ^expected}]}} =
               EirinchanWeb.BanList.page(
                 Enum.take(boards, 2),
                 %{"search" => ""},
                 %{"sort_by" => field},
                 1,
                 1
               )
    end
  end
end
