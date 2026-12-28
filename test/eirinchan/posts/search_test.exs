defmodule Eirinchan.Posts.SearchTest do
  use Eirinchan.DataCase, async: false

  alias Eirinchan.Posts

  test "single board compatibility keeps exact filters, wildcards and rejection limits" do
    board = board_fixture()

    {:ok, post, _} =
      Posts.create_post(
        board,
        %{"body" => "hello world", "subject" => "Two Words", "post" => "New Topic"},
        config: Eirinchan.Runtime.Config.compose(nil, %{}, board.config_overrides),
        request: %{referer: "http://example.test/#{board.uri}/index.html"}
      )

    assert {:ok, [found]} = Posts.search_posts(board, ~s(h?llo subject:"two words"))
    assert found.id == post.id
    assert {:ok, []} = Posts.search_posts(board, "subject:two")
    assert {:query_too_broad, []} = Posts.search_posts(board, "***")
    assert {:query_too_complex, []} = Posts.search_posts(board, "one two", max_terms: 1)

    assert {:query_too_broad, [_]} =
             Posts.search_posts(board, "thread:#{post.public_id}", limit: 1)
  end
end
