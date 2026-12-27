defmodule EirinchanWeb.PostControllerTest do
  use EirinchanWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  alias Eirinchan.Moderation.LogEntry
  alias Eirinchan.Posts.Post
  alias Eirinchan.Posts.PublicIds
  alias Eirinchan.Repo
  alias Eirinchan.ThreadWatcher

  test "upload checks enforce CSRF and board access without submitting a post", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{board_locked: true}})
    params = %{"board" => board.uri, "image_count" => "1"}
    assert %{"csrf" => true} = conn |> post("/api/post/check", params) |> json_response(403)

    csrf = get(conn, "/csrf-token")
    token = json_response(csrf, 200)["csrf_token"]

    result =
      csrf
      |> recycle()
      |> put_req_header("x-csrf-token", token)
      |> post("/api/post/check", params)

    assert %{"error_code" => "board_locked"} = json_response(result, 403)
    assert ["private, no-store"] = get_resp_header(result, "cache-control")
    refute Repo.exists?(from p in Post, where: p.board_id == ^board.id)
  end

  test "image age restrictions apply before transfer but do not block video", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{ipaccess_time: 3}})

    for {images, status, expected} <- [
          {"1", 403, %{"error_code" => "ipaccess_time"}},
          {"0", 200, %{"allowed" => true}}
        ] do
      csrf = get(conn, "/csrf-token")
      token = json_response(csrf, 200)["csrf_token"]

      response =
        csrf
        |> recycle()
        |> put_req_header("x-csrf-token", token)
        |> post("/api/post/check", %{"board" => board.uri, "image_count" => images})
        |> json_response(status)

      assert Map.take(response, Map.keys(expected)) == expected
    end
  end

  test "upload checks reject missing, full and locked reply targets", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{image_hard_limit: 1}})
    thread = thread_fixture(board)
    id = Integer.to_string(PublicIds.public_id(thread))

    check = fn target, images, status ->
      csrf = get(conn, "/csrf-token")
      token = json_response(csrf, 200)["csrf_token"]

      csrf
      |> recycle()
      |> put_req_header("x-csrf-token", token)
      |> post("/api/post/check", %{
        "board" => board.uri,
        "thread" => target,
        "image_count" => images
      })
      |> json_response(status)
    end

    assert %{"allowed" => true} = check.(id, "1", 200)
    assert %{"error_code" => "thread_not_found"} = check.("99999999", "1", 404)
    assert %{"error_code" => "image_hard_limit"} = check.(id, "2", 422)
    Repo.update!(Ecto.Changeset.change(thread, locked: true))
    assert %{"error_code" => "thread_locked"} = check.(id, "1", 403)
  end

  test "classic posting redirects OP creation to the thread page", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "name" => "anon",
        "subject" => "launch",
        "body" => "first post",
        "post" => "New Topic"
      })

    thread_path = redirected_to(conn)
    thread_page = conn |> recycle() |> get(thread_path) |> html_response(200)

    assert thread_path =~ ~r|/#{board.uri}/res/\d+\.html|
    assert thread_page =~ "first post"
    assert thread_page =~ "launch"

    conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "name" => "anon",
        "subject" => "launch",
        "body" => "second post",
        "post" => "New Topic"
      })

    thread_path = redirected_to(conn) |> String.split("#") |> hd()
    thread_page = conn |> recycle() |> get(thread_path) |> html_response(200)

    assert redirected_to(conn) =~ ~r|/#{board.uri}/res/\d+\.html|
    assert thread_page =~ "second post"
    assert thread_page =~ "launch"
  end

  test "json posting returns reply metadata", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})
    thread = thread_fixture(board, %{body: "thread body", subject: "thread subject"})
    referer = "http://www.example.com/#{board.uri}/index.html"

    token = browser_token("reply-watch")

    conn =
      conn
      |> put_req_cookie("__Host-eirinchan_browser", Eirinchan.BrowserIdentity.issue(token))
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(PublicIds.public_id(thread)),
        "body" => "reply body",
        "json_response" => "1",
        "post" => "New Reply"
      })

    thread_id = PublicIds.public_id(thread)

    assert %{
             "id" => id,
             "thread_id" => ^thread_id,
             "redirect" => redirect,
             "noko" => false,
             "watcher_count" => 0,
             "watcher_unread_count" => 0,
             "watcher_you_count" => 0
           } = json_response(conn, 200)

    assert redirect == "/#{board.uri}/res/#{thread_id}.html#p#{id}"
    assert ThreadWatcher.watched?(token, board.uri, thread.id)
    assert ThreadWatcher.watch_metrics(token).watcher_count == 0

    [{cookie_name, cookie}] =
      Enum.filter(conn.resp_cookies, fn {name, _cookie} ->
        String.starts_with?(name, "eirinchan_posted_")
      end)

    assert cookie_name =~ ~r/^eirinchan_posted_[0-9a-f]{16}$/

    assert Jason.decode!(cookie.value) == %{
             "draft" => "eirinchan:draft:#{board.uri}:#{thread_id}",
             "url" => referer
           }

    assert cookie.max_age == 120
    assert cookie.same_site == "Lax"
  end

  test "api posting returns reply metadata without legacy json_response", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})
    thread = thread_fixture(board, %{body: "thread body", subject: "thread subject"})
    referer = "http://www.example.com/#{board.uri}/index.html"
    token = browser_token("reply-watch-api")

    csrf_conn = get(conn, "/csrf-token")
    %{"csrf_token" => csrf_token} = json_response(csrf_conn, 200)

    conn =
      csrf_conn
      |> recycle()
      |> put_req_cookie("__Host-eirinchan_browser", Eirinchan.BrowserIdentity.issue(token))
      |> put_req_header("accept", "application/json")
      |> put_req_header("x-csrf-token", csrf_token)
      |> put_req_header("referer", referer)
      |> post("/api/post", %{
        "board" => board.uri,
        "thread" => Integer.to_string(PublicIds.public_id(thread)),
        "body" => "reply body",
        "post" => "New Reply"
      })

    thread_id = PublicIds.public_id(thread)

    assert %{
             "id" => id,
             "thread_id" => ^thread_id,
             "redirect" => redirect,
             "noko" => false,
             "watcher_count" => 0,
             "watcher_unread_count" => 0,
             "watcher_you_count" => 0
           } = json_response(conn, 200)

    assert redirect == "/#{board.uri}/res/#{thread_id}.html#p#{id}"
    assert ThreadWatcher.watched?(token, board.uri, thread.id)
    assert ThreadWatcher.watch_metrics(token).watcher_count == 0
  end

  test "a reply-created watch appears only after a later reply from another browser", %{
    conn: conn
  } do
    board = board_fixture(%{title: "Latent Watchers"})
    thread = thread_fixture(board, %{body: "thread body"})
    first_token = browser_token("latent-first")
    second_token = browser_token("latent-second")

    first_response =
      conn
      |> put_req_cookie("__Host-eirinchan_browser", Eirinchan.BrowserIdentity.issue(first_token))
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(PublicIds.public_id(thread)),
        "body" => "first reply",
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"watcher_count" => 0} = json_response(first_response, 200)
    assert ThreadWatcher.watch_metrics(first_token).watcher_count == 0

    second_response =
      conn
      |> recycle()
      |> put_req_cookie("__Host-eirinchan_browser", Eirinchan.BrowserIdentity.issue(second_token))
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(PublicIds.public_id(thread)),
        "body" => "later reply",
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"watcher_count" => 0} = json_response(second_response, 200)

    assert %{watcher_count: 1, watcher_unread_count: 1} =
             ThreadWatcher.watch_metrics(first_token)

    assert ThreadWatcher.watch_metrics(second_token).watcher_count == 0
  end

  test "api posting rejects requests without csrf with json error payload", %{conn: conn} do
    board = board_fixture(%{title: "Technology", config_overrides: %{force_image_op: false}})

    conn =
      conn
      |> put_req_header("accept", "application/json")
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/api/post", %{
        "board" => board.uri,
        "body" => "first post",
        "post" => "New Topic"
      })

    assert %{
             "csrf" => true,
             "error" => "Your tab is out of date. Refreshing the CSRF token and retrying."
           } = json_response(conn, 403)
  end

  test "posting falls back to password cookie when the submitted password is blank", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})

    conn =
      conn
      |> put_req_cookie("password", "cookiepw")
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "subject" => "cookie password",
        "body" => "first post",
        "password" => "",
        "post" => "New Topic"
      })

    thread_path = redirected_to(conn)
    [public_id] = Regex.run(~r{/res/(\d+)}, thread_path, capture: :all_but_first)

    post = Repo.get_by!(Post, board_id: board.id, public_id: String.to_integer(public_id))

    refute post.password == "cookiepw"
    assert Eirinchan.CredentialHash.verify("cookiepw", post.password, :post_delete)
  end

  test "classic reply posting redirects back to the thread anchor", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})
    thread = thread_fixture(board, %{body: "thread body"})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(PublicIds.public_id(thread)),
        "email" => "noko",
        "body" => "reply body",
        "post" => "New Reply"
      })

    redirect_path = redirected_to(conn)

    assert redirect_path =~ ~r|/#{board.uri}/res/#{PublicIds.public_id(thread)}.*#p\d+|
    assert conn |> recycle() |> get(redirect_path) |> html_response(200) =~ "reply body"
  end

  test "posting forms no longer expose noko or nonoko options", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})
    thread = thread_fixture(board, %{body: "thread body"})

    board_page =
      conn
      |> get("/#{board.uri}")
      |> html_response(200)

    thread_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/res/#{PublicIds.public_id(thread)}.html")
      |> html_response(200)

    refute board_page =~ ~s(value="noko")
    refute board_page =~ ~s(value="nonoko")
    refute thread_page =~ ~s(value="noko")
    refute thread_page =~ ~s(value="nonoko")
  end

  test "json cross-thread reply html renders one canonically ordered server-side (You) marker", %{
    conn: conn
  } do
    board = board_fixture(%{title: "Technology"})
    target_thread = thread_fixture(board, %{body: "target body", subject: "target subject"})
    quoting_thread = thread_fixture(board, %{body: "quoting body", subject: "quoting subject"})
    referer = "http://www.example.com/#{board.uri}/index.html"
    token = browser_token("show-yous-ajax")

    first_reply_conn =
      conn
      |> put_req_cookie("browser_token", token)
      |> put_req_cookie("show_yous", "true")
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(target_thread.id),
        "body" => "first owned reply",
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"id" => first_reply_id} = json_response(first_reply_conn, 200)

    second_reply_conn =
      conn
      |> recycle()
      |> put_req_cookie("browser_token", token)
      |> put_req_cookie("show_yous", "true")
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(quoting_thread.id),
        "body" => ">>#{first_reply_id}",
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"html" => html} = json_response(second_reply_conn, 200)
    assert html =~ ~s|<span class="own_post">(You)</span>|

    assert html =~
             ~s|&gt;&gt;#{first_reply_id}</a> <span class="quote-annotations" data-quote-annotations><small data-quote-annotation="you">(You)</small> <small data-quote-annotation="cross-thread">(Cross-Thread)</small></span>|
  end

  test "posting accepts legacy regist payloads and old field aliases", %{conn: conn} do
    board = board_fixture(%{title: "Technology", config_overrides: %{force_image_op: false}})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "name" => "anon",
        "sub" => "launch",
        "com" => "first post",
        "mode" => "regist",
        "json_response" => "1"
      })

    assert %{"id" => thread_id, "thread_id" => thread_id} = json_response(conn, 200)

    conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "resto" => Integer.to_string(thread_id),
        "message" => "legacy reply",
        "mode" => "regist",
        "json_response" => "1"
      })

    assert %{"thread_id" => ^thread_id} = json_response(conn, 200)
  end

  test "successful OP posts set a draft-clear cookie", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})
    referer = "http://www.example.com/#{board.uri}/index.html"

    conn =
      conn
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", %{
        "name" => "anon",
        "subject" => "launch",
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => _id} = json_response(conn, 200)

    [{cookie_name, cookie}] =
      Enum.filter(conn.resp_cookies, fn {name, _cookie} ->
        String.starts_with?(name, "eirinchan_posted_")
      end)

    assert cookie_name =~ ~r/^eirinchan_posted_[0-9a-f]{16}$/

    assert Jason.decode!(cookie.value) == %{
             "draft" => "eirinchan:draft:#{board.uri}:new",
             "url" => referer
           }

    assert cookie.max_age == 120
    assert cookie.same_site == "Lax"
  end

  test "successful OP posts normalize draft-clear cookie urls", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})
    referer = "http://www.example.com/#{board.uri}/index.html#reply"

    conn =
      conn
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", %{
        "name" => "anon",
        "subject" => "launch",
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => _id} = json_response(conn, 200)

    [{_cookie_name, cookie}] =
      Enum.filter(conn.resp_cookies, fn {name, _cookie} ->
        String.starts_with?(name, "eirinchan_posted_")
      end)

    assert Jason.decode!(cookie.value) == %{
             "draft" => "eirinchan:draft:#{board.uri}:new",
             "url" => "http://www.example.com/#{board.uri}/index.html"
           }
  end

  test "posting stores uploads and serves them back under board src paths", %{conn: conn} do
    board = board_fixture()
    upload = upload_fixture("served.png", "served-image")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    stored_bytes = thread.file_path |> Eirinchan.Uploads.filesystem_path() |> File.read!()

    page =
      conn
      |> recycle()
      |> get("/#{board.uri}")
      |> html_response(200)

    assert page =~ thread.thumb_path

    file_conn =
      conn
      |> recycle()
      |> get(thread.file_path)

    assert response(file_conn, 200) == stored_bytes
    assert get_resp_header(file_conn, "content-type") == ["image/png; charset=utf-8"]

    thumb_conn =
      conn
      |> recycle()
      |> get(thread.thumb_path)

    assert response(thumb_conn, 200) != ""
    assert get_resp_header(thumb_conn, "content-type") == ["image/png; charset=utf-8"]
  end

  test "posting converts avif uploads to stored png files", %{conn: conn} do
    board = board_fixture()
    upload = avif_upload_fixture("sample.avif", geometry: "18x12")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "avif post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    assert thread.file_name == "sample.png"
    assert thread.file_path =~ ~r|^/#{board.uri}/src/\d+\.png$|
    assert thread.thumb_path =~ ~r|^/#{board.uri}/thumb/\d+s\.png$|
    assert thread.file_type == "image/png"
    assert thread.image_width == 18
    assert thread.image_height == 12

    file_conn =
      conn
      |> recycle()
      |> get(thread.file_path)

    assert response(file_conn, 200) != ""
    assert get_resp_header(file_conn, "content-type") == ["image/png; charset=utf-8"]
  end

  test "posting converts webp uploads to stored png files", %{conn: conn} do
    board = board_fixture()
    upload = animated_webp_upload_fixture("sample.webp")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "webp post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    assert thread.file_name == "sample.png"
    assert thread.file_path =~ ~r|^/#{board.uri}/src/\d+\.png$|
    assert thread.thumb_path =~ ~r|^/#{board.uri}/thumb/\d+s\.png$|
    assert thread.file_type == "image/png"

    file_conn =
      conn
      |> recycle()
      |> get(thread.file_path)

    assert response(file_conn, 200) != ""
    assert get_resp_header(file_conn, "content-type") == ["image/png; charset=utf-8"]
  end

  test "posting converts heic uploads to stored png files", %{conn: conn} do
    board = board_fixture()
    upload = heic_upload_fixture("sample.heic")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "heic post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    assert thread.file_name == "sample.png"
    assert thread.file_path =~ ~r|^/#{board.uri}/src/\d+\.png$|
    assert thread.thumb_path =~ ~r|^/#{board.uri}/thumb/\d+s\.png$|
    assert thread.file_type == "image/png"
    assert thread.image_width == 18
    assert thread.image_height == 12

    file_conn =
      conn
      |> recycle()
      |> get(thread.file_path)

    assert response(file_conn, 200) != ""
    assert get_resp_header(file_conn, "content-type") == ["image/png; charset=utf-8"]
  end

  test "posting accepts animated gif uploads", %{conn: conn} do
    board = board_fixture()
    upload = animated_gif_upload_fixture("animated.gif")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "animated gif post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    assert thread.file_type == "image/gif"
    assert thread.thumb_path =~ ~r/\.gif$/
  end

  test "posting accepts mp4 uploads with jpg thumbnails", %{conn: conn} do
    board = board_fixture()
    upload = video_upload_fixture("clip.mp4")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "video post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    assert thread.file_type == "video/mp4"
    assert thread.thumb_path =~ ~r/\.jpg$/
  end

  test "posting accepts YouTube embeds and renders the lazy embed block", %{conn: conn} do
    board = board_fixture()

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "embed body",
        "embed" => "https://youtu.be/dQw4w9WgXcQ",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id, "thread_id" => id} = json_response(create_conn, 200)

    page =
      conn
      |> recycle()
      |> get("/#{board.uri}")
      |> html_response(200)

    assert page =~ ~s(class="video-container")
    assert page =~ "img.youtube.com/vi/dQw4w9WgXcQ/0.jpg"
  end

  test "posting accepts embeds and file uploads together with embed rendered first", %{conn: conn} do
    board = board_fixture()
    upload = upload_fixture("embed-file.png", "embed-file")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "embed and file",
        "embed" => "https://youtu.be/dQw4w9WgXcQ",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id, "thread_id" => id} = json_response(create_conn, 200)

    page =
      conn
      |> recycle()
      |> get("/#{board.uri}")
      |> html_response(200)

    assert page =~ ~s(class="video-container")
    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    assert page =~ thread.file_path

    {embed_index, _} = :binary.match(page, "video-container")
    {file_index, _} = :binary.match(page, thread.file_path)

    assert embed_index < file_index
  end

  test "posting accepts YouTube embeds from the bare board route referer", %{conn: conn} do
    board = board_fixture()
    conn = %{conn | host: "www.example.com", port: 4001}

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com:4001/#{board.uri}")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "embed body",
        "embed" => "https://www.youtube.com/watch?v=yujV_rWiU-0",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id, "thread_id" => id} = json_response(create_conn, 200)
  end

  test "posting accepts catalog page referers", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{force_image_op: false}})
    conn = %{conn | host: "www.example.com", port: 4001}

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com:4001/#{board.uri}/catalog.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "posted from catalog",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id, "thread_id" => id} = json_response(create_conn, 200)
  end

  test "posting rejects invalid embed urls", %{conn: conn} do
    board = board_fixture()

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "embed body",
        "embed" => "https://example.com/not-youtube",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => error, "error_code" => "invalid_embed"} = json_response(conn, 422)
    assert error =~ "Couldn't make sense"
  end

  test "posting serves allowed non-image uploads with placeholder thumbs", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{allowed_ext_files: [".png", ".jpg", ".jpeg", ".gif", ".txt"]}
      })

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => raw_upload_fixture("notes.txt", "hello"),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    page =
      conn
      |> recycle()
      |> get("/#{board.uri}")
      |> html_response(200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    assert page =~ thread.thumb_path

    file_conn =
      conn
      |> recycle()
      |> get(thread.file_path)

    assert response(file_conn, 200) == "hello"
    assert get_resp_header(file_conn, "content-type") == ["text/plain; charset=utf-8"]

    thumb_conn =
      conn
      |> recycle()
      |> get(thread.thumb_path)

    assert response(thumb_conn, 200) != ""
    assert get_resp_header(thumb_conn, "content-type") == ["image/png; charset=utf-8"]
  end

  test "posting accepts multi-file uploads and renders extra file thumbs", %{conn: conn} do
    board = board_fixture()

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "files" => [
          upload_fixture("first.png", "first"),
          upload_fixture("second.gif", "second")
        ],
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    page =
      conn
      |> recycle()
      |> get("/#{board.uri}")
      |> html_response(200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    [extra] = thread.extra_files
    assert page =~ thread.thumb_path
    assert page =~ extra.thumb_path

    thread_json =
      conn
      |> recycle()
      |> put_req_header("accept", "application/json")
      |> get("/api/#{board.uri}/res/#{id}")
      |> json_response(200)

    assert [op | _] = thread_json["posts"]
    assert length(op["extra_files"]) == 1
  end

  test "posting accepts numbered file params used by drag and drop uploader", %{conn: conn} do
    board = board_fixture()

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload_fixture("first.png", "first"),
        "file2" => upload_fixture("second.gif", "second"),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    thread_json =
      conn
      |> recycle()
      |> put_req_header("accept", "application/json")
      |> get("/api/#{board.uri}/res/#{id}")
      |> json_response(200)

    assert [op | _] = thread_json["posts"]
    assert length(op["extra_files"]) == 1
    assert hd(op["extra_files"])["ext"] == ".gif"
  end

  test "posting accepts spoiler uploads and exposes spoiler metadata", %{conn: conn} do
    board = board_fixture()

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "files" => [
          upload_fixture("first.png", "first"),
          upload_fixture("second.gif", "second")
        ],
        "spoiler" => "1",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)

    page =
      conn
      |> recycle()
      |> get("/#{board.uri}")
      |> html_response(200)

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    [extra] = thread.extra_files
    assert page =~ thread.thumb_path
    assert page =~ extra.thumb_path

    thread_json =
      conn
      |> recycle()
      |> put_req_header("accept", "application/json")
      |> get("/api/#{board.uri}/res/#{id}")
      |> json_response(200)

    assert [op | _] = thread_json["posts"]
    assert op["spoiler"] == 1
    assert hd(op["extra_files"])["spoiler"] == 1
  end

  test "spoiler thumbnails preserve their served image format and collapse animation", %{
    conn: conn
  } do
    board = board_fixture()

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "format-correct spoiler thumbnails",
        "files" => [
          upload_fixture("first.jpg", "spoiler-jpeg"),
          animated_gif_upload_fixture("animated.gif")
        ],
        "spoiler" => "1",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)
    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    [extra] = thread.extra_files

    assert detected_mime(thread.thumb_path) == "image/jpeg"
    assert detected_mime(extra.thumb_path) == "image/gif"

    assert {"1", 0} =
             System.cmd(
               "identify",
               ["-format", "%n", Eirinchan.Uploads.filesystem_path(extra.thumb_path)],
               stderr_to_stdout: true
             )
  end

  test "posting applies OP-specific extension allowlists", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{allowed_ext_files: [".png", ".jpg"], allowed_ext_files_op: [".txt"]}
      })

    op_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => raw_upload_fixture("notes.txt", "hello"),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => thread_id} = json_response(op_conn, 200)

    reply_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(thread_id),
        "body" => "reply body",
        "file" => raw_upload_fixture("reply.txt", "hello"),
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"error" => "File type not allowed."} = json_response(reply_conn, 422)
  end

  test "posting rejects extension-spoofed non-image uploads", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{allowed_ext_files: [".png", ".jpg", ".jpeg", ".gif", ".txt"]}
      })

    spoofed_upload =
      duplicate_upload_fixture(upload_fixture("real.png", "png-bytes"), "notes.txt")

    response_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => spoofed_upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "File type not allowed."} = json_response(response_conn, 422)
  end

  test "posting rejects remote uploads even when legacy config enables them", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{upload_by_url_enabled: true, upload_by_url_allow_private_hosts: true}
      })

    source_upload = upload_fixture("remote.png", "remote-image")
    server = serve_upload_fixture(File.read!(source_upload.path), "remote.png")
    on_exit(server.stop)

    response_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file_url" => server.url,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Upload failed."} = json_response(response_conn, 500)
  end

  test "posting times out remote uploads according to config", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          upload_by_url_enabled: true,
          upload_by_url_allow_private_hosts: true,
          upload_by_url_timeout_ms: 50
        }
      })

    server = serve_stalled_upload("slow.png", delay_ms: 250)
    on_exit(server.stop)

    response_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file_url" => server.url,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Upload failed."} = json_response(response_conn, 500)
  end

  test "posting rejects private remote upload hosts by default", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{upload_by_url_enabled: true}})
    source_upload = upload_fixture("remote.png", "remote-image")
    server = serve_upload_fixture(File.read!(source_upload.path), "remote.png")
    on_exit(server.stop)

    response_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file_url" => server.url,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Upload failed."} = json_response(response_conn, 500)
  end

  test "posting rejects remote uploads larger than max_filesize", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          upload_by_url_enabled: true,
          upload_by_url_allow_private_hosts: true,
          max_filesize: 128
        }
      })

    source_upload = upload_fixture("remote.png", content: String.duplicate("x", 1024))
    server = serve_upload_fixture(File.read!(source_upload.path), "remote.png")
    on_exit(server.stop)

    response_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file_url" => server.url,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Upload failed."} = json_response(response_conn, 500)
  end

  test "posting enforces required image uploads and file validation errors", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{force_image_op: true}})

    missing_file =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "File required."} = json_response(missing_file, 422)

    bad_type =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload_fixture("bad.txt", "bad"),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "File type not allowed."} = json_response(bad_type, 422)

    invalid_image =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => raw_upload_fixture("fake.png", <<0x89, "PNG\r\n", 0x1A, "\ncorrupt">>),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Invalid image."} = json_response(invalid_image, 422)
  end

  test "posting reports file or sticker required when allow_sticker_op is enabled", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{force_image_op: true, allow_sticker_op: true}})

    missing_file =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "File or sticker required."} = json_response(missing_file, 422)
  end

  test "invalid image failures log bounded diagnostics without filenames or image bytes", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{force_image_op: true}})

    unique_name = "diag-#{System.unique_integer([:positive])}.png"

    {conn, captured_log} =
      with_log(fn ->
        conn
        |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
        |> post(~p"/#{board.uri}/post", %{
          "body" => "first post",
          "file" => raw_upload_fixture(unique_name, <<0x89, "PNG\r\n", 0x1A, "\ncorrupt">>),
          "json_response" => "1",
          "post" => "New Topic"
        })
      end)

    assert %{"error" => "Invalid image."} = json_response(conn, 422)

    metadata = event_payload(captured_log, "post.rejected")
    [diagnostic] = metadata["invalid_image_diagnostics"]

    assert metadata["branch"] == "post"
    assert metadata["content_type"] =~ "multipart/"
    assert metadata["browser_identity_present"] == true
    assert is_binary(metadata["client_id"])
    refute Map.has_key?(metadata, "post_context")
    refute Map.has_key?(metadata, "params")
    refute Map.has_key?(metadata, "query_string")
    refute Map.has_key?(metadata, "remote_ip")

    assert metadata["uploads"] == [%{"format" => ".png", "size" => 15}]
    assert diagnostic["index"] == 1
    assert diagnostic["format"] == ".png"
    assert diagnostic["decoder_status"] != 0
    assert diagnostic["quarantined"] == false
    refute Jason.encode!(metadata) =~ unique_name
    refute Map.has_key?(diagnostic, "magic_bytes_hex")
  end

  test "posting enforces image dimension limits", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{max_image_width: 8, max_image_height: 8}})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload_fixture("wide.png", geometry: "12x9"),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Image dimensions too large."} = json_response(conn, 422)
  end

  test "posting corrects a mislabeled image using its detected format", %{
    conn: conn
  } do
    board = board_fixture(%{config_overrides: %{force_image_op: true}})

    mislabeled_png =
      upload_fixture("real.png")
      |> Map.put(:filename, "real.jpg")
      |> Map.put(:content_type, "image/jpeg")

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => mislabeled_png,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(conn, 200)
    assert {:ok, [thread]} = Eirinchan.Posts.get_thread(board, id)
    assert thread.file_name == "real.png"
    assert thread.file_type == "image/png"
    assert String.ends_with?(thread.file_path, ".png")
    assert thread.thumb_path
  end

  test "posting rejects a mislabeled image when the actual format is disabled for new threads", %{
    conn: conn
  } do
    board =
      board_fixture(%{config_overrides: %{force_image_op: true, allowed_ext_files_op: [".png"]}})

    disguised_jpeg =
      upload_fixture("real.jpg")
      |> Map.put(:filename, "real.png")
      |> Map.put(:content_type, "image/png")

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => disguised_jpeg,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error_code" => "mime_exploit"} = json_response(conn, 422)
  end

  test "posting rejects invalid avif uploads", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{force_image_op: true}})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => raw_upload_fixture("fake.avif", <<0, 0, 0, 24, "ftypavif", 0::96>>),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Invalid image."} = json_response(conn, 422)
  end

  test "posting enforces image hard limits for file replies", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{image_hard_limit: 1}})

    thread_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload_fixture("thread.png", "thread"),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => thread_id} = json_response(thread_conn, 200)

    reply_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(thread_id),
        "body" => "reply body",
        "file" => upload_fixture("reply.png", "reply"),
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"error" => "Thread has reached its maximum image limit."} =
             json_response(reply_conn, 422)
  end

  test "posting allows file-only replies without a body", %{conn: conn} do
    board = board_fixture()

    thread_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload_fixture("thread.png", "thread"),
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => thread_id} = json_response(thread_conn, 200)

    reply_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "thread" => Integer.to_string(thread_id),
        "body" => " \n\t ",
        "file" => upload_fixture("reply.png", "reply"),
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"thread_id" => ^thread_id, "id" => _reply_id} = json_response(reply_conn, 200)
  end

  test "posting enforces split multi-file size limits", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{max_filesize: 150, multiimage_method: "split"}})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "files" => [
          upload_fixture("first.png", content: "first", geometry: "64x64"),
          upload_fixture("second.png", content: "second", geometry: "64x64")
        ],
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "File too large."} = json_response(conn, 422)
  end

  test "api posting returns the sample filename rejection alert", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{reject_sample_filenames: true}})
    referer = "http://www.example.com/#{board.uri}/index.html"
    csrf_conn = get(conn, "/csrf-token")
    %{"csrf_token" => csrf_token} = json_response(csrf_conn, 200)

    conn =
      csrf_conn
      |> recycle()
      |> put_req_header("accept", "application/json")
      |> put_req_header("x-csrf-token", csrf_token)
      |> put_req_header("referer", referer)
      |> post("/api/post", %{
        "board" => board.uri,
        "body" => "first post",
        "file" => upload_fixture("preview_sample.png", "sample"),
        "post" => "New Topic"
      })

    assert %{
             "error" => "Your files contain a sample image. Try again with the full version!"
           } = json_response(conn, 422)
  end

  test "posting rejects duplicate files when global duplicate mode is enabled", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{duplicate_file_mode: "global"}})
    upload = upload_fixture("first.png", "same-bytes")
    duplicate_upload = duplicate_upload_fixture(upload, "second.png")

    first_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => _id} = json_response(first_conn, 200)

    duplicate_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "second post",
        "file" => duplicate_upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Duplicate file."} = json_response(duplicate_conn, 422)
  end

  test "posting rejects an identical recent thread", %{conn: conn} do
    board = board_fixture()
    referer = "http://www.example.com/#{board.uri}/index.html"

    attrs = %{
      "subject" => "duplicate subject",
      "body" => "duplicate body",
      "json_response" => "1",
      "post" => "New Topic"
    }

    first_conn =
      conn
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", attrs)

    assert %{"id" => _id} = json_response(first_conn, 200)

    duplicate_conn =
      first_conn
      |> recycle()
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", attrs)

    assert %{
             "error" => "An identical thread was posted too recently.",
             "error_code" => "duplicate_thread"
           } = json_response(duplicate_conn, 422)
  end

  test "posting returns the duplicate post rejection through the JSON alert pipeline", %{
    conn: conn
  } do
    board = board_fixture()
    thread = thread_fixture(board)
    referer = "http://www.example.com/#{board.uri}/index.html"
    token = browser_token("duplicate-post-alert")

    attrs = %{
      "thread" => Integer.to_string(PublicIds.public_id(thread)),
      "body" => "I miss him",
      "json_response" => "1",
      "post" => "New Reply"
    }

    first_conn =
      conn
      |> put_req_cookie("__Host-eirinchan_browser", Eirinchan.BrowserIdentity.issue(token))
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", attrs)

    assert %{"id" => _id} = json_response(first_conn, 200)

    duplicate_conn =
      first_conn
      |> recycle()
      |> put_req_cookie("__Host-eirinchan_browser", Eirinchan.BrowserIdentity.issue(token))
      |> put_req_header("referer", referer)
      |> post(~p"/#{board.uri}/post", attrs)

    assert %{
             "error" => "You already posted that recently.",
             "error_code" => "duplicate_post"
           } = json_response(duplicate_conn, 422)
  end

  test "posting redirects use canonical slug thread paths when slugify is enabled", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{slugify: true}})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "subject" => "Slug redirect subject",
        "body" => "first post",
        "post" => "New Topic"
      })

    thread_path = redirected_to(conn)
    assert thread_path =~ "-slug-redirect-subject.html"
    assert conn |> recycle() |> get(thread_path) |> html_response(200) =~ "first post"
  end

  test "posting rejects replies to unknown threads", %{conn: conn} do
    board = board_fixture(%{title: "Technology"})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "thread" => "999999",
        "body" => "reply body",
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"error" => "Thread not found"} = json_response(conn, 404)
  end

  test "posting rejects invalid referers and locked boards", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{board_locked: true}})

    locked_response =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Board is locked."} = json_response(locked_response, 403)

    open_board = board_fixture()

    bad_referer =
      conn
      |> recycle()
      |> put_req_header("referer", "http://invalid.example/nope")
      |> post(~p"/#{open_board.uri}/post", %{
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Invalid referer."} = json_response(bad_referer, 403)
  end

  test "posting enforces body length and line limits", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{max_body: 5, maximum_lines: 2}})

    too_long =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "123456",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "The body was too long."} = json_response(too_long, 422)

    too_many_lines =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "a\nb\nc",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Your post contains too many lines!"} = json_response(too_many_lines, 422)
  end

  test "country-only links use the generic spam response", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          block_country_url_only: true,
          user_flag: true,
          multiple_flags: true,
          user_flags: %{"spc" => "Space"}
        }
      })

    submit = fn flag, body ->
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => body,
        "user_flag" => flag,
        "json_response" => "1",
        "post" => "New Topic"
      })
    end

    for {flag, body} <- [
          {"country", "https://example.org"},
          {" Country, country ", "  HTTP://example.org/one\n\t https://example.org/two?q=1  "}
        ] do
      assert %{"error_code" => "antispam", "error" => "Spam filter triggered."} =
               submit.(flag, body) |> json_response(422)
    end

    refute Repo.exists?(from p in Post, where: p.board_id == ^board.id)
    assert %{"id" => _} = submit.("country", "Read https://example.org") |> json_response(200)
  end

  test "URL-only posts remain allowed with additional flags or the filter disabled", %{conn: conn} do
    for {enabled, flag} <- [{true, "country,spc"}, {false, "country"}] do
      board =
        board_fixture(%{
          config_overrides: %{
            block_country_url_only: enabled,
            user_flag: true,
            multiple_flags: true,
            user_flags: %{"spc" => "Space"}
          }
        })

      assert %{"id" => _} =
               conn
               |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
               |> post(~p"/#{board.uri}/post", %{
                 "body" => "https://example.org/#{board.uri}",
                 "user_flag" => flag,
                 "json_response" => "1",
                 "post" => "New Topic"
               })
               |> json_response(200)
    end
  end

  test "posting rejects invalid user flags", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{user_flag: true, user_flags: %{"sau" => "Sauce", "spc" => "Space"}}
      })

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "user_flag" => "invalid",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"error" => "Invalid flag selection."} = json_response(conn, 422)
  end

  test "posting preserves repeated multiple user flags", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          user_flag: true,
          multiple_flags: true,
          user_flags: %{"sau" => "Sauce", "spc" => "Space"}
        }
      })

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "user_flag" => "sau, spc, sau",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => thread_id} = json_response(conn, 200)

    thread_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/res/#{thread_id}.html")
      |> html_response(200)

    assert length(Regex.scan(~r/title="Sauce"/, thread_page)) == 2
    assert length(Regex.scan(~r/title="Space"/, thread_page)) == 1
  end

  test "posting auto-injects country flags from connection metadata", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          country_flags: true,
          country_flag_data: %{"187.180.254.75" => %{code: "mx", name: "Mexico"}}
        }
      })

    conn =
      conn
      |> Map.put(:remote_ip, {187, 180, 254, 75})
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => thread_id} = json_response(conn, 200)

    thread_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/res/#{thread_id}.html")
      |> html_response(200)

    assert thread_page =~ ~s(title="Mexico")
  end

  test "posting rejects invalid captcha responses", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          captcha: %{enabled: true, provider: "hcaptcha", expected_response: "ok"}
        }
      })

    {conn, captured_log} =
      with_log(fn ->
        conn
        |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
        |> post(~p"/#{board.uri}/post", %{
          "body" => "first post",
          "json_response" => "1",
          "post" => "New Topic"
        })
      end)

    assert %{
             "error" => "Captcha validation failed.",
             "error_code" => "invalid_captcha",
             "refresh_captcha" => true,
             "captcha_provider" => "hcaptcha",
             "captcha_field" => "h-captcha-response",
             "captcha_refresh_token" => _
           } = json_response(conn, 422)

    metadata = event_payload(captured_log, "post.rejected")
    assert metadata["reason"] == "invalid_captcha"
    assert metadata["status"] == 422
  end

  test "posting validates hosted captcha providers over http", %{conn: conn} do
    server = serve_json_response(~s({"success":true}))

    on_exit(fn ->
      server.stop.()
    end)

    board =
      board_fixture(%{
        config_overrides: %{
          force_image_op: false,
          captcha: %{
            enabled: true,
            provider: "hcaptcha",
            verify_url: server.url,
            secret: "topsecret"
          }
        }
      })

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic",
        "h-captcha-response" => "remote-ok"
      })

    assert %{"id" => _id, "thread_id" => _thread_id} = json_response(conn, 200)
  end

  test "posting rejects active banned ips", %{conn: conn} do
    board = board_fixture()

    {:ok, _ban} =
      Eirinchan.Bans.create_ban(%{
        board_id: board.id,
        ip_subnet: "203.0.113.0/24",
        reason: "Spam wave",
        expires_at: DateTime.add(DateTime.utc_now(), 24 * 60 * 60, :second)
      })

    csrf = get(conn, "/csrf-token")

    check =
      csrf
      |> recycle()
      |> Map.put(:remote_ip, {203, 0, 113, 9})
      |> put_req_header("x-csrf-token", json_response(csrf, 200)["csrf_token"])
      |> post("/api/post/check", %{"board" => board.uri, "image_count" => "1"})

    assert %{"error_code" => "banned"} = json_response(check, 403)

    conn =
      conn
      |> Map.put(:remote_ip, {203, 0, 113, 9})
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{
             "appeal_available" => true,
             "ban_id" => _ban_id,
             "banned" => true,
             "error" => "You are banned."
           } = json_response(conn, 403)
  end

  test "classic posting renders a ban appeal page for banned ips", %{conn: conn} do
    board = board_fixture()

    {:ok, ban} =
      Eirinchan.Bans.create_ban(%{
        board_id: board.id,
        ip_subnet: "203.0.113.0/24",
        reason: "Spam wave",
        expires_at: DateTime.add(DateTime.utc_now(), 60 * 60 * 24, :second)
      })

    conn =
      conn
      |> Map.put(:remote_ip, {203, 0, 113, 9})
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "post" => "New Topic"
      })

    response = html_response(conn, 403)

    assert response =~ "Banned!"
    assert response =~ "Spam wave"
    assert response =~ "name=\"ban_id\" value=\"#{ban.id}\""
    assert response =~ "name=\"appeal\""
  end

  test "post endpoint accepts ban appeals", %{conn: conn} do
    board = board_fixture()

    {:ok, ban} =
      Eirinchan.Bans.create_ban(%{
        board_id: board.id,
        ip_subnet: "203.0.113.0/24",
        reason: "Spam"
      })

    conn =
      conn
      |> Map.put(:remote_ip, {203, 0, 113, 4})
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "appeal_ban_id" => Integer.to_string(ban.id),
        "appeal" => "Please review",
        "json_response" => "1"
      })

    assert %{"appeal_id" => _id, "status" => "ok"} = json_response(conn, 200)
  end

  test "report branch creates a report and returns thread redirect metadata", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{slugify: true}})
    thread = thread_fixture(board, %{subject: "Reported subject", body: "Thread body"})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "report_post_id" => Integer.to_string(PublicIds.public_id(thread)),
        "reason" => "Spam thread",
        "json_response" => "1"
      })

    assert %{"report_id" => _id, "redirect" => redirect, "status" => "ok"} =
             json_response(conn, 200)

    assert redirect =~ "/#{board.uri}/res/#{PublicIds.public_id(thread)}-reported-subject.html"
  end

  test "report branch rejects unknown posts", %{conn: conn} do
    board = board_fixture()

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "report_post_id" => "999999",
        "reason" => "Spam thread",
        "json_response" => "1"
      })

    assert %{"error" => "Post not found"} = json_response(conn, 404)
  end

  test "report branch is rate limited by public flood controls", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{flood_time: 60, flood_ip_count: 1}})
    thread = thread_fixture(board, %{body: "Thread body"})

    first_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "report_post_id" => Integer.to_string(PublicIds.public_id(thread)),
        "reason" => "Spam thread",
        "json_response" => "1"
      })

    assert %{"status" => "ok"} = json_response(first_conn, 200)

    second_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "report_post_id" => Integer.to_string(PublicIds.public_id(thread)),
        "reason" => "Spam thread",
        "json_response" => "1"
      })

    assert %{"error_code" => "antispam"} = json_response(second_conn, 422)
  end

  test "delete branch removes replies and returns thread redirect metadata", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{slugify: true}})

    thread =
      thread_fixture(board, %{subject: "Delete target", body: "Thread body", password: "threadpw"})

    reply_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "thread" => Integer.to_string(PublicIds.public_id(thread)),
        "body" => "Reply body",
        "password" => "replypw",
        "json_response" => "1",
        "post" => "New Reply"
      })

    assert %{"id" => reply_id} = json_response(reply_conn, 200)

    reply = Repo.get_by!(Post, board_id: board.id, public_id: reply_id)
    {:ok, _reply} = Repo.update(Ecto.Changeset.change(reply, ip_subnet: "203.0.113.44"))

    delete_conn =
      conn
      |> recycle()
      |> Map.put(:remote_ip, {198, 51, 100, 77})
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(reply_id),
        "password" => "replypw",
        "json_response" => "1"
      })

    assert %{
             "deleted_post_id" => ^reply_id,
             "thread_deleted" => false,
             "redirect" => redirect
           } = json_response(delete_conn, 200)

    assert redirect =~ "/#{board.uri}/res/#{PublicIds.public_id(thread)}-delete-target.html"

    log =
      Repo.one!(
        from log in LogEntry,
          where:
            log.board_uri == ^board.uri and
              like(log.text, ^"%Self-deleted post No. #{reply_id}%")
      )

    assert log.actor_ip == "198.51.100.77"
    refute log.actor_ip == "203.0.113.44"
  end

  test "delete branch removes threads and redirects to the board", %{conn: conn} do
    board = board_fixture()

    thread =
      thread_fixture(board, %{subject: "Delete thread", body: "Thread body", password: "threadpw"})

    delete_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(PublicIds.public_id(thread)),
        "password" => "threadpw",
        "json_response" => "1"
      })

    assert %{
             "deleted_post_id" => deleted_post_id,
             "thread_deleted" => true,
             "redirect" => redirect
           } = json_response(delete_conn, 200)

    assert deleted_post_id == PublicIds.public_id(thread)
    assert redirect == "/#{board.uri}"
  end

  test "delete file only preserves a deleted-file placeholder in rebuilt thread html", %{
    conn: conn
  } do
    board = board_fixture()

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "body" => "Thread body",
        "password" => "threadpw",
        "files" => [upload_fixture("first.png", "first")],
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => thread_id} = json_response(create_conn, 200)

    delete_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(thread_id),
        "password" => "threadpw",
        "file" => "on",
        "json_response" => "1"
      })

    assert %{
             "deleted_post_id" => ^thread_id,
             "file_deleted_only" => true,
             "thread_deleted" => false
           } = json_response(delete_conn, 200)

    thread_html =
      conn
      |> recycle()
      |> get("/#{board.uri}/res/#{thread_id}.html")
      |> html_response(200)

    assert thread_html =~ ~s(src="/static/deleted.png")
    refute thread_html =~ ~s(File: <a href="deleted")

    assert Repo.exists?(
             from log in LogEntry,
               where:
                 log.board_uri == ^board.uri and
                   like(log.text, ^"%Self-deleted files from post No. #{thread_id}%")
           )
  end

  test "delete file only rejects incorrect passwords", %{conn: conn} do
    board = board_fixture()

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "body" => "Thread body",
        "password" => "threadpw",
        "files" => [upload_fixture("first.png", "first")],
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => thread_id} = json_response(create_conn, 200)

    delete_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(thread_id),
        "password" => "wrong",
        "file" => "on",
        "json_response" => "1"
      })

    assert %{"error" => "Incorrect password."} = json_response(delete_conn, 403)
  end

  test "delete branch rejects incorrect passwords", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board, %{password: "threadpw"})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(thread.id),
        "password" => "wrong",
        "json_response" => "1"
      })

    assert %{"error" => "Incorrect password."} = json_response(conn, 403)
  end

  test "delete reports a recoverable conflict while media is being updated", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board, %{password: "threadpw"})
    parent = self()

    task =
      Task.async(fn ->
        Eirinchan.MediaMutation.with_post(board, thread.public_id, Eirinchan.Repo, fn ->
          send(parent, :media_locked)
          receive do: (:release -> :ok)
        end)
      end)

    assert_receive :media_locked, 2_000

    try do
      result =
        conn
        |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
        |> post("/#{board.uri}/post", %{
          "delete_post_id" => to_string(thread.public_id),
          "password" => "threadpw",
          "json_response" => "1"
        })

      assert %{"error" => "Media changed or is being updated. Refresh the page and try again."} =
               json_response(result, 409)
    after
      send(task.pid, :release)
      Task.await(task)
    end
  end

  test "hourly deletion limit counts successful replies and threads together", %{conn: _conn} do
    board =
      board_fixture(%{
        config_overrides: %{max_post_deletions_per_hour: 3}
      })

    first_thread =
      thread_fixture(board, %{password: "first-thread-pw", body: "first deletion-limit thread"})

    first_reply = reply_fixture(board, first_thread, %{password: "first-reply-pw"})

    second_thread =
      thread_fixture(board, %{password: "second-thread-pw", body: "second deletion-limit thread"})

    blocked_thread =
      thread_fixture(board, %{
        password: "blocked-thread-pw",
        body: "blocked deletion-limit thread"
      })

    browser_cookie = Eirinchan.BrowserIdentity.issue(browser_token("hourly-delete-limit"))

    delete_post = fn post, password ->
      %{build_conn() | remote_ip: {198, 51, 100, 91}}
      |> put_req_cookie("__Host-eirinchan_browser", browser_cookie)
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(PublicIds.public_id(post)),
        "password" => password,
        "json_response" => "1"
      })
    end

    wrong_password_conn = delete_post.(first_reply, "wrong")
    assert %{"error" => "Incorrect password."} = json_response(wrong_password_conn, 403)

    reply_delete_conn = delete_post.(first_reply, "first-reply-pw")
    assert %{"thread_deleted" => false} = json_response(reply_delete_conn, 200)

    first_thread_delete_conn = delete_post.(first_thread, "first-thread-pw")
    assert %{"thread_deleted" => true} = json_response(first_thread_delete_conn, 200)

    second_thread_delete_conn = delete_post.(second_thread, "second-thread-pw")
    assert %{"thread_deleted" => true} = json_response(second_thread_delete_conn, 200)

    blocked_conn = delete_post.(blocked_thread, "blocked-thread-pw")

    assert %{
             "error" => "You've deleted too many posts this hour.",
             "error_code" => "too_many_deletions"
           } = json_response(blocked_conn, 429)

    assert {:ok, _thread} = Eirinchan.Posts.get_post(board, blocked_thread.id)

    assert 3 ==
             Eirinchan.Antispam.list_public_activity_entries("198.51.100.91", repo: Repo)
             |> Enum.count(&(&1.activity == "post_delete"))
  end

  test "failed public deletions still consume the action flood allowance", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{flood_time: 60, flood_ip_count: 1}})
    thread = thread_fixture(board, %{password: "threadpw"})
    post_id = Integer.to_string(PublicIds.public_id(thread))

    first_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => post_id,
        "password" => "wrong",
        "json_response" => "1"
      })

    assert %{"error" => "Incorrect password."} = json_response(first_conn, 403)

    second_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => post_id,
        "password" => "wrong-again",
        "json_response" => "1"
      })

    assert %{"error_code" => "antispam"} = json_response(second_conn, 422)
  end

  test "delete branch rejects otherwise valid deletion after configured age", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{delete_post_max_age_minutes: 3}})
    thread = thread_fixture(board, %{password: "threadpw"})
    old_timestamp = DateTime.add(DateTime.utc_now(), -4 * 60, :second)

    Repo.update_all(
      from(post in Post, where: post.id == ^thread.id),
      set: [inserted_at: old_timestamp]
    )

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(PublicIds.public_id(thread)),
        "password" => "threadpw",
        "json_response" => "1"
      })

    assert %{
             "error" => "You can't delete a post this old! (3 minutes)",
             "error_code" => "post_too_old"
           } = json_response(conn, 422)

    assert {:ok, _thread} = Eirinchan.Posts.get_post(board, thread.id)
  end

  test "delete branch does not fall back to the password cookie when the submitted password is blank",
       %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board, %{password: "threadpw"})

    conn =
      conn
      |> put_req_cookie("password", "threadpw")
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(thread.id),
        "password" => "",
        "json_response" => "1"
      })

    assert %{"error" => "Incorrect password."} = json_response(conn, 403)
    assert {:ok, _thread} = Eirinchan.Posts.get_post(board, thread.id)
  end

  test "delete branch is rate limited by public flood controls", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{flood_time: 60, flood_ip_count: 1}})

    first_thread =
      thread_fixture(board, %{subject: "Delete one", body: "Thread body", password: "threadpw1"})

    second_thread =
      thread_fixture(board, %{subject: "Delete two", body: "Thread body", password: "threadpw2"})

    first_delete_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(PublicIds.public_id(first_thread)),
        "password" => "threadpw1",
        "json_response" => "1"
      })

    assert %{"thread_deleted" => true} = json_response(first_delete_conn, 200)

    second_delete_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "delete_post_id" => Integer.to_string(PublicIds.public_id(second_thread)),
        "password" => "threadpw2",
        "json_response" => "1"
      })

    assert %{"error_code" => "antispam"} = json_response(second_delete_conn, 422)
  end

  test "legacy mode payloads can delete and report posts", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board, %{body: "Thread body", password: "threadpw"})

    report_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "mode" => "report",
        "delete[]" => [Integer.to_string(PublicIds.public_id(thread))],
        "reason" => "legacy report"
      })

    assert redirected_to(report_conn) == "/#{board.uri}/res/#{PublicIds.public_id(thread)}.html"
    [report] = Eirinchan.Reports.list_reports(board)
    assert report.post_id == thread.id

    delete_conn =
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "mode" => "delete",
        "delete[]" => [Integer.to_string(PublicIds.public_id(thread))],
        "pwd" => "threadpw"
      })

    assert redirected_to(delete_conn) == "/#{board.uri}"
    assert {:error, :not_found} = Eirinchan.Posts.get_thread(board, PublicIds.public_id(thread))
  end

  test "public delete form payload deletes selected post instead of treating submit value as id",
       %{
         conn: conn
       } do
    board = board_fixture()
    thread = thread_fixture(board, %{password: "threadpw"})

    conn =
      conn
      |> put_req_header(
        "referer",
        "http://www.example.com/#{board.uri}/res/#{PublicIds.public_id(thread)}.html"
      )
      |> post("/post.php", %{
        "board" => board.uri,
        "delete_#{PublicIds.public_id(thread)}" => "on",
        "password" => "threadpw",
        "delete" => "Delete",
        "_csrf_token" => Plug.CSRFProtection.get_csrf_token()
      })

    assert redirected_to(conn) == "/#{board.uri}"
  end

  test "quick post controls legacy report payload reports the selected post", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board, %{body: "Thread body"})

    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "delete_#{PublicIds.public_id(thread)}" => "",
        "reason" => "quick report",
        "report" => "Report"
      })

    assert redirected_to(conn) == "/#{board.uri}/res/#{PublicIds.public_id(thread)}.html"
    [report] = Eirinchan.Reports.list_reports(board)
    assert report.post_id == thread.id
  end

  defp detected_mime(public_path) do
    {mime, 0} =
      System.cmd(
        "file",
        ["--mime-type", "-b", Eirinchan.Uploads.filesystem_path(public_path)],
        stderr_to_stdout: true
      )

    String.trim(mime)
  end

  defp event_payload(log, event) do
    log
    |> String.split("\n", trim: true)
    |> Enum.find_value(fn line ->
      with [_, json] <- Regex.run(~r/event (\{.*\})$/, line),
           {:ok, payload} <- Jason.decode(json),
           true <- payload["event"] == event do
        payload
      else
        _ -> nil
      end
    end)
    |> case do
      nil -> flunk("missing structured #{event} event in log: #{log}")
      payload -> payload
    end
  end
end
