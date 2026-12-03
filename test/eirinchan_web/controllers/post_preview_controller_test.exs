defmodule EirinchanWeb.PostPreviewControllerTest do
  use EirinchanWeb.ConnCase, async: false

  alias Eirinchan.Posts.PublicIds
  alias Eirinchan.Repo

  test "a reply preview contains just the requested post and preserves quote navigation", %{
    conn: conn
  } do
    board = board_fixture(%{config_overrides: %{noko50_min: 1}})
    thread = thread_fixture(board, %{body: "Opening post should be absent"})
    quoted = reply_fixture(board, thread, %{body: "Quoted reply should be absent"})

    reply =
      reply_fixture(board, thread, %{body: ">>#{PublicIds.public_id(quoted)}\nOld reply <script>"})

    _newer = reply_fixture(board, thread, %{body: "Newer reply should be absent"})

    post_id = PublicIds.public_id(reply)
    conn = get(conn, "/#{board.uri}/res/preview/#{post_id}")
    page = html_response(conn, 200)
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert get_resp_header(conn, "etag") == []
    assert page =~ "Old reply &lt;script&gt;"
    refute page =~ "should be absent"
    refute page =~ "<html"
    {:ok, document} = Floki.parse_fragment(page)

    assert Floki.attribute(document, ".post.reply", "data-quote-preview") == [to_string(post_id)]
    assert Floki.attribute(document, ".post.reply", "data-board") == [board.uri]
    assert [quoted_href] = Floki.attribute(document, ".body [data-highlight-reply]", "href")
    assert String.ends_with?(quoted_href, "##{PublicIds.public_id(quoted)}")
    refute quoted_href =~ "+50"
    assert Floki.find(document, "form, input, .ip-link") == []
  end

  test "an opening post includes its media", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board)

    thread =
      thread
      |> Ecto.Changeset.change(%{
        file_path: "/#{board.uri}/src/preview.png",
        thumb_path: "/#{board.uri}/thumb/preview.png",
        file_type: "image/png",
        image_width: 100,
        image_height: 80
      })
      |> Repo.update!()

    page =
      conn
      |> get("/#{board.uri}/res/preview/#{PublicIds.public_id(thread)}")
      |> html_response(200)

    {:ok, document} = Floki.parse_fragment(page)
    assert Floki.attribute(document, ".post.op .files img.post-image", "src") == [thread.thumb_path]
  end

  test "the preview is scoped to the board and a deleted reply returns 404", %{conn: conn} do
    first_board = board_fixture()
    second_board = board_fixture()
    thread = thread_fixture(first_board)
    reply = reply_fixture(first_board, thread, %{body: "Only on the first board"})
    id = PublicIds.public_id(reply)

    assert conn |> get("/#{second_board.uri}/res/preview/#{id}") |> response(404) == ""
    Repo.delete!(reply)

    assert conn |> recycle() |> get("/#{first_board.uri}/res/preview/#{id}") |> response(404) ==
             ""

    assert conn |> recycle() |> get("/#{first_board.uri}/res/preview/2147483648") |> response(404) ==
             ""
  end
end
