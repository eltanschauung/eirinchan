defmodule Eirinchan.ListPageDataTest do
  use Eirinchan.DataCase, async: false

  alias Eirinchan.Posts
  alias Eirinchan.Runtime.Config

  test "fetches the capped index in a single thread query" do
    board = board_fixture()
    thread_fixture(board, %{body: "One"})
    thread_fixture(board, %{body: "Two"})
    newest = thread_fixture(board, %{body: "Three"})
    config = Config.compose(nil, %{}, %{threads_per_page: 1, max_pages: 2})
    handler = {__MODULE__, make_ref()}

    :ok =
      :telemetry.attach(handler, [:eirinchan, :repo, :query], &__MODULE__.query_event/4, self())

    on_exit(fn -> :telemetry.detach(handler) end)

    assert {:ok, pages} = Posts.list_page_data(board, config: config)
    assert Enum.map(pages, & &1.page) == [1, 2]
    assert Enum.all?(pages, &(length(&1.threads) == 1))
    assert %{threads: [%{thread: %{id: id}}]} = hd(pages)
    assert id == newest.id
    assert_receive {:index_thread_query, query}
    refute String.contains?(query, "count(")
    refute_receive {:index_thread_query, _}, 0
  end

  test "an empty board keeps its single empty first page" do
    board = board_fixture()
    assert {:ok, [%{page: 1, total_pages: 1, threads: []}]} = Posts.list_page_data(board)
  end

  def query_event(_event, _measurements, metadata, recipient) do
    query = String.downcase(Map.get(metadata, :query, ""))

    if String.contains?(query, ~s("posts")) and String.contains?(query, ~s("thread_id" is null)) do
      send(recipient, {:index_thread_query, query})
    end
  end
end
