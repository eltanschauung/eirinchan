defmodule EirinchanWeb.BoardManagementControllerTest do
  use EirinchanWeb.ConnCase, async: false
  import Ecto.Query, only: [from: 2]

  alias Eirinchan.Posts.PublicIds

  alias Eirinchan.ThreadWatcher

  setup do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-board-themes-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    :ok
  end

  test "creates, updates, shows, and deletes boards over HTTP", %{conn: conn} do
    moderator = moderator_fixture()

    conn =
      conn
      |> login_moderator(moderator)
      |> put_secure_manage_token()
      |> put_req_header("accept", "application/json")

    conn =
      post(conn, ~p"/manage/boards", %{
        uri: "tech",
        title: "Technology",
        subtitle: "Wired",
        config_overrides: %{force_body: true}
      })

    assert %{
             "data" => %{
               "uri" => "tech",
               "title" => "Technology",
               "subtitle" => "Wired",
               "config_overrides" => %{"force_body" => true}
             }
           } = json_response(conn, 201)

    assert %{"data" => %{"uri" => "tech"}} =
             conn
             |> recycle()
             |> login_moderator(moderator)
             |> get(~p"/manage/boards/tech")
             |> json_response(200)

    assert %{"data" => %{"title" => "Technology+"}} =
             conn
             |> recycle()
             |> login_moderator(moderator)
             |> put_secure_manage_token()
             |> patch(~p"/manage/boards/tech", %{title: "Technology+"})
             |> json_response(200)

    assert response(
             conn
             |> recycle()
             |> login_moderator(moderator)
             |> put_secure_manage_token()
             |> delete(~p"/manage/boards/tech"),
             204
           )

    assert %{"error" => "not_found"} =
             conn
             |> recycle()
             |> login_moderator(moderator)
             |> get(~p"/manage/boards/tech")
             |> json_response(404)
  end

  test "does not delete the configured primary board", %{conn: conn} do
    board = board_fixture(%{uri: "b", title: "Primary"})

    response =
      conn
      |> login_moderator(moderator_fixture(%{role: "admin"}))
      |> put_secure_manage_token()
      |> delete(~p"/manage/boards/#{board.uri}")
      |> json_response(422)

    assert response == %{"error" => "primary_board"}
    assert Eirinchan.Boards.get_board_by_uri("b")
  end

  test "board page loads through the DB-backed board context", %{conn: conn} do
    board_fixture(%{uri: "meta", title: "Meta"})
    board = board_fixture(%{title: "Technology", subtitle: "Wired"})

    response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ "/#{board.uri}/ - Technology"
    assert response =~ "Wired"

    assert response =~ ~s(name="eirinchan:active-page" content="index")
    assert response =~ ~s(name="eirinchan:board-name" content="#{board.uri}")

    assert response =~ ~s(href="/stylesheets/style.css)
    assert response =~ ~s(id="stylesheet" href="/stylesheets/yotsuba.css)
    assert response =~ ~s(data-stylesheet="yotsuba.css")
    assert response =~ ~s(src="/main.js)
    assert response =~ ~s(title="Meta">meta</a>)
    assert response =~ ~s(action="/search.php")
    assert response =~ ~s(name="board" value="#{board.uri}")
    assert response =~ "No threads yet."
    refute response =~ ~s(name="user_flag")
    assert response =~ ~s(name="embed")
  end

  test "board pages honor board default themes before any saved board stylesheet", %{conn: conn} do
    board =
      board_fixture(%{
        uri: "qa",
        title: "Question & Answer",
        config_overrides: %{default_theme: "vichan"}
      })

    response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(id="stylesheet" href="/stylesheets/style.css)
    assert response =~ ~s(data-stylesheet="style.css")
    assert response =~ ~s(name="eirinchan:selected-style" content="Yotsuba B")
  end

  test "board-scoped saved styles override board defaults on board pages", %{conn: conn} do
    board =
      board_fixture(%{
        uri: "qa",
        title: "Question & Answer",
        config_overrides: %{default_theme: "vichan"}
      })

    response =
      conn
      |> put_req_cookie("board_themes", ~s({"qa":"tomorrow"}))
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(id="stylesheet" href="/stylesheets/tomorrow.css)
    assert response =~ ~s(data-stylesheet="tomorrow.css")
    assert response =~ ~s(name="eirinchan:selected-style" content="Tomorrow")
  end

  test "board pages use their dark default before first paint when the client prefers dark", %{
    conn: conn
  } do
    board =
      board_fixture(%{
        uri: "darkdefault",
        title: "Dark Default",
        config_overrides: %{default_theme: "vichan", default_theme_dark: "tomorrow"}
      })

    light_response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert light_response =~ ~s(id="stylesheet" href="/stylesheets/style.css)
    assert light_response =~ ~s(data-auto-theme-light-name="vichan")
    assert light_response =~ ~s(data-auto-theme-dark-name="tomorrow")
    assert light_response =~ ~s(src="/js/theme-preference.js)

    dark_response =
      conn
      |> put_req_cookie("eirinchan_color_scheme", "dark")
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert dark_response =~ ~s(id="stylesheet" href="/stylesheets/tomorrow.css)
    assert dark_response =~ ~s(data-stylesheet="tomorrow.css")
    assert dark_response =~ ~s(name="eirinchan:selected-style" content="Tomorrow")
    assert dark_response =~ ~s(data-auto-theme-light-name="vichan")
    assert dark_response =~ ~s(data-auto-theme-dark-name="tomorrow")
    assert dark_response =~ ~s(src="/js/theme-preference.js)
  end

  test "an explicit board style remains stronger than the board dark default", %{conn: conn} do
    board =
      board_fixture(%{
        uri: "darkoverride",
        title: "Dark Override",
        config_overrides: %{default_theme: "vichan", default_theme_dark: "tomorrow"}
      })

    response =
      conn
      |> put_req_cookie("eirinchan_color_scheme", "dark")
      |> put_req_cookie("board_themes", ~s({"#{board.uri}":"yotsuba"}))
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(id="stylesheet" href="/stylesheets/yotsuba.css)
    assert response =~ ~s(data-stylesheet="yotsuba.css")
    assert response =~ ~s(name="eirinchan:selected-style" content="Yotsuba")
    refute response =~ "data-auto-theme-dark-name"
    refute response =~ "/js/theme-preference.js"
  end

  test "board pages require private cache revalidation", %{conn: conn} do
    board = board_fixture(%{uri: "cachetest", title: "Cache Test"})

    conn =
      conn
      |> get(~p"/#{board.uri}")

    assert html_response(conn, 200) =~ "/#{board.uri}/ - #{board.title}"

    assert get_resp_header(conn, "cache-control") == ["private, no-cache"]

    assert get_resp_header(conn, "pragma") == ["no-cache"]
    assert get_resp_header(conn, "expires") == ["0"]
  end

  test "board page renders archive link from board config", %{conn: conn} do
    board =
      board_fixture(%{
        uri: "arc",
        title: "Archive Test",
        config_overrides: %{archive_url: "https://archive.example.test/arc/"}
      })

    response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(href="https://archive.example.test/arc/")
    assert response =~ "[Archive]"
  end

  test "board page renders updater controls and refresh target", %{conn: conn} do
    board =
      board_fixture(%{
        uri: "update",
        title: "Update Test",
        config_overrides: %{auto_updater_poll_interval_seconds: 9}
      })

    response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(id="updater")
    assert response =~ ~s(data-live-updater="true")
    assert response =~ ~s(data-page-kind="index")
    assert response =~ ~s(data-poll-interval-seconds="9")
    assert response =~ ~s(id="update_thread")
    assert response =~ ~s(class="live-page-indicator")
    assert response =~ ~s(id="auto_update_status")
    assert response =~ ~s(id="update_secs")
    assert response =~ ~s(id="board-refresh-target")
  end

  test "board page renders watch links for threads", %{conn: conn} do
    board = board_fixture(%{uri: "watchlinks", title: "Watch Links"})
    thread = thread_fixture(board, %{body: "Watching"})

    response =
      conn
      |> put_req_cookie("browser_token", browser_token("board-management-create"))
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(data-thread-id="#{PublicIds.public_id(thread)}")
    assert response =~ ~s(data-board="#{board.uri}")
    assert response =~ "data-thread-watch"
    refute response =~ ~s(class="thread-watch-toggle")
    refute response =~ "[Watch]"
  end

  test "board page uses configured catalog name in search links", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")

    board =
      board_fixture(%{
        uri: "orin",
        title: "Orin Test",
        config_overrides: %{catalog_name: "Orin"}
      })

    response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(href="/#{board.uri}/catalog.html")
    assert response =~ "[Orin]"
    refute response =~ "[Catalog]"
  end

  test "board page fragment renders refresh target only", %{conn: conn} do
    board = board_fixture(%{uri: "frag", title: "Fragment Test"})

    response =
      conn
      |> get(~p"/#{board.uri}?fragment=1")
      |> html_response(200)

    assert response =~ ~s(id="board-refresh-target")
    refute response =~ ~s(<html)
    refute response =~ ~s(action="/search.php")
  end

  test "catalog fragment renders grid only", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")
    board = board_fixture(%{uri: "catfrag", title: "Catalog Fragment"})
    thread = thread_fixture(board, %{body: "Catalog thread"})

    response =
      conn
      |> get(~p"/#{board.uri}/catalog.html?fragment=1")
      |> html_response(200)

    assert response =~ ~s(id="Grid")
    assert response =~ ~s(data-board="#{board.uri}")
    assert response =~ ~s(data-thread-id="#{PublicIds.public_id(thread)}")
    assert response =~ ~s(data-watched="false")
    refute response =~ ~s(<html)
    refute response =~ ~s(Return to Index)
  end

  test "board fragment md5 is stable across requests", %{conn: conn} do
    board = board_fixture(%{uri: "stablemd5", title: "Stable Md5"})
    _thread = thread_fixture(board, %{body: "Thread body"})

    md5_a =
      conn
      |> get(~p"/#{board.uri}?fragment=md5")
      |> response(200)
      |> String.trim()

    md5_b =
      conn
      |> recycle()
      |> get(~p"/#{board.uri}?fragment=md5")
      |> response(200)
      |> String.trim()

    assert md5_a == md5_b
  end

  test "board fragments honor if-none-match without returning a body", %{conn: conn} do
    board = board_fixture(%{uri: "fragmentetag", title: "Fragment ETag"})
    _thread = thread_fixture(board, %{body: "Thread body"})

    md5 =
      conn
      |> get(~p"/#{board.uri}?fragment=md5")
      |> response(200)
      |> String.trim()

    etag = ~s("#{md5}")

    not_modified =
      conn
      |> recycle()
      |> put_req_header("if-none-match", etag)
      |> get(~p"/#{board.uri}?fragment=1")

    assert response(not_modified, 304) == ""
    assert get_resp_header(not_modified, "etag") == [etag]
    assert get_resp_header(not_modified, "cache-control") == ["private, no-cache"]
  end

  test "board fragment md5 changes after an existing thread is edited", %{conn: conn} do
    board = board_fixture(%{uri: "editedmd5", title: "Edited Md5"})
    thread = thread_fixture(board, %{body: "Before edit"})

    md5_before =
      conn
      |> get(~p"/#{board.uri}?fragment=md5")
      |> response(200)
      |> String.trim()

    assert {:ok, _updated} =
             Eirinchan.Posts.update_post(
               board,
               PublicIds.public_id(thread),
               %{"body" => "After edit"}
             )

    md5_after =
      conn
      |> recycle()
      |> get(~p"/#{board.uri}?fragment=md5")
      |> response(200)
      |> String.trim()

    refute md5_before == md5_after
  end

  test "catalog fragment md5 is stable across requests", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")
    board = board_fixture(%{uri: "catmd5", title: "Catalog Md5"})
    _thread = thread_fixture(board, %{body: "Thread body"})

    md5_a =
      conn
      |> get(~p"/#{board.uri}/catalog.html?fragment=md5")
      |> response(200)
      |> String.trim()

    md5_b =
      conn
      |> recycle()
      |> get(~p"/#{board.uri}/catalog.html?fragment=md5")
      |> response(200)
      |> String.trim()

    assert md5_a == md5_b
  end

  test "board page renders global message as a blotter above the search form", %{conn: conn} do
    :ok = Eirinchan.Settings.persist_instance_config(%{global_message: "Important notice"})
    board = board_fixture(%{uri: "blottertest", title: "Blotter Test"})

    response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(<div class="blotter">Important notice</div>)

    blotter_pos =
      response
      |> :binary.match(~s(<div class="blotter">Important notice</div>))
      |> elem(0)

    search_pos =
      response
      |> :binary.match("<!-- Start Search Form -->")
      |> elem(0)

    assert blotter_pos < search_pos
  end

  test "board page resolves stats placeholders in global message", %{conn: conn} do
    :ok =
      Eirinchan.Settings.persist_instance_config(%{global_message: "PPH: {stats.posts_perhour}"})

    board = board_fixture(%{uri: "pphtest", title: "PPH Test"})
    thread = thread_fixture(board)
    _reply = reply_fixture(board, thread)

    response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(<div class="blotter">PPH: 2</div>)
    refute response =~ "{stats.posts_perhour}"
  end

  test "board page resolves users_10minutes placeholder in global message", %{conn: conn} do
    :ets.delete_all_objects(:eirinchan_browser_presence)

    :ok =
      Eirinchan.Settings.persist_instance_config(%{
        global_message: "Users: {stats.users_10minutes}"
      })

    board = board_fixture(%{uri: "user10test", title: "User 10 Test"})

    response =
      conn
      |> put_req_cookie("browser_token", browser_token("board-management-update"))
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ "Users: 1"
    refute response =~ "{stats.users_10minutes}"
  end

  test "board pages honor explicit post form row toggles", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          user_flag: true,
          user_flags: %{"sau" => "Sauce"},
          enable_embedding: true,
          post_form_embed: false
        }
      })

    response =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert response =~ ~s(name="user_flag")
    refute response =~ ~s(name="embed")
  end

  test "board pages render previews, omitted counts, and pagination", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{threads_per_page: 1, threads_preview: 1}})
    thread = thread_fixture(board, %{body: "Older body", subject: "Older"})

    conn
    |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
    |> post(~p"/#{board.uri}/post", %{
      "thread" => Integer.to_string(PublicIds.public_id(thread)),
      "body" => "Reply one",
      "post" => "New Reply"
    })

    conn
    |> recycle()
    |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
    |> post(~p"/#{board.uri}/post", %{
      "thread" => Integer.to_string(PublicIds.public_id(thread)),
      "body" => "Reply two",
      "post" => "New Reply"
    })

    conn
    |> recycle()
    |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
    |> post(~p"/#{board.uri}/post", %{
      "body" => "Newer body",
      "subject" => "Newer",
      "post" => "New Topic"
    })

    first_page =
      conn
      |> recycle()
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    second_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/2.html")
      |> html_response(200)

    assert first_page =~ "Newer"
    assert first_page =~ "/#{board.uri}/2.html"
    assert first_page =~ ~s(id="post-moderation-fields")
    assert first_page =~ ~s(id="delete_)
    assert second_page =~ "Older"
    assert second_page =~ "1 posts"
    assert second_page =~ "Reply two"
    assert second_page =~ ~s(id="post-moderation-fields")
    assert second_page =~ ~s(id="delete_)
  end

  test "index.html resolves to the first board page", %{conn: conn} do
    board = board_fixture(%{uri: "meta#{System.unique_integer([:positive])}", title: "Meta"})

    page =
      conn
      |> get("/#{board.uri}/index.html")
      |> html_response(200)

    assert page =~ "/#{board.uri}/ - #{board.title}"
  end

  test "board pages render formatted quote links in thread previews", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board, %{body: "Opening body"})
    reply_fixture(board, thread, %{body: ">>#{PublicIds.public_id(thread)}\n>quoted line"})

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert page =~
             ~s(href="/#{board.uri}/res/#{PublicIds.public_id(thread)}.html##{PublicIds.public_id(thread)}")

    assert page =~ ~s(class="quote")
  end

  test "board pages render noko50 link for qualifying threads after reply link", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{noko50_min: 1, noko50_count: 100}
      })

    thread = thread_fixture(board, %{body: "Opening body", subject: "Thread"})
    reply_fixture(board, thread, %{body: "Reply one"})
    runtime_board = Eirinchan.Boards.BoardRecord.to_board(board)

    board_config =
      Eirinchan.Runtime.Config.compose(
        nil,
        Eirinchan.Settings.current_instance_config(),
        board.config_overrides || %{},
        board: runtime_board
      )

    noko50_path = Eirinchan.ThreadPaths.thread_path(board, thread, board_config, noko50: true)

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert page =~ ~s([Reply]</a>)
    assert page =~ ~s([Last 100 Posts])

    assert Regex.match?(
             ~r/\[Reply\]<\/a>\s*<a href="#{Regex.escape(noko50_path)}">\s*\[Last 100 Posts\]\s*<\/a>/,
             page
           )
  end

  test "catalog page renders thread summaries across board pages", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")
    board = board_fixture(%{config_overrides: %{threads_per_page: 1}})

    conn
    |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
    |> post(~p"/#{board.uri}/post", %{
      "body" => "First body",
      "subject" => "First thread",
      "post" => "New Topic"
    })

    conn
    |> recycle()
    |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
    |> post(~p"/#{board.uri}/post", %{
      "body" => "Second body",
      "subject" => "Second thread",
      "post" => "New Topic"
    })

    catalog_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    assert catalog_page =~ "Catalog"
    assert catalog_page =~ "First thread"
    assert catalog_page =~ "Second thread"
    assert catalog_page =~ ~s(name="delete_post_id")
  end

  test "catalog subtitle visibility is board-configured", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")

    board =
      board_fixture(%{
        subtitle: "Configurable catalog subtitle",
        config_overrides: %{show_catalog_subtitle: false}
      })

    page = conn |> get("/#{board.uri}/catalog.html") |> html_response(200)

    refute page =~ "Configurable catalog subtitle"
  end

  test "catalog page links qualifying threads to noko50", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")

    board =
      board_fixture(%{
        uri: "noko#{System.unique_integer([:positive])}",
        config_overrides: %{noko50_min: 1}
      })

    thread = thread_fixture(board, %{subject: "Noko catalog"})
    _reply = reply_fixture(board, thread, %{body: "reply"})

    catalog_page =
      conn
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    assert catalog_page =~ ~s(href="/#{board.uri}/res/#{PublicIds.public_id(thread)}+50.html")
  end

  test "board index post number links qualifying threads to noko50", %{conn: conn} do
    board =
      board_fixture(%{
        uri: "indexnoko#{System.unique_integer([:positive])}",
        config_overrides: %{noko50_min: 1}
      })

    thread = thread_fixture(board, %{subject: "Noko index"})
    reply = reply_fixture(board, thread, %{body: "reply"})

    page =
      conn
      |> get("/#{board.uri}")
      |> html_response(200)

    assert page =~
             ~s(href="/#{board.uri}/res/#{PublicIds.public_id(thread)}+50.html##{PublicIds.public_id(thread)}")

    assert page =~
             ~s(href="/#{board.uri}/res/#{PublicIds.public_id(thread)}+50.html#q#{PublicIds.public_id(reply)}")
  end

  test "catalog page only renders moderator controls for logged-in moderators", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")

    board = board_fixture(%{uri: "catmod", title: "Catalog Moderation"})
    _thread = thread_fixture(board, %{body: "catalog controls"})
    moderator = moderator_fixture(%{role: "admin"})

    anonymous_page =
      conn
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    refute anonymous_page =~ ~s(class="controls op")
    refute anonymous_page =~ "[D]"
    refute anonymous_page =~ "[D+]"

    moderator_page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    assert moderator_page =~ ~s(class="controls op")
    assert moderator_page =~ "[D]"
    assert moderator_page =~ "[D+]"
    assert moderator_page =~ ~s(/mod.php?/#{board.uri}/delete/)
    assert moderator_page =~ ~s(/mod.php?/#{board.uri}/deletebyip/)
  end

  test "catalog page paginates independently when enabled", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")

    board =
      board_fixture(%{
        config_overrides: %{
          threads_per_page: 1,
          catalog_pagination: true,
          catalog_threads_per_page: 2
        }
      })

    for subject <- ["First thread", "Second thread", "Third thread"] do
      conn
      |> recycle()
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "#{subject} body",
        "subject" => subject,
        "post" => "New Topic"
      })
    end

    first_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    second_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/catalog/2.html")
      |> html_response(200)

    assert first_page =~ ~s(href="/#{board.uri}/catalog/2.html")
    assert first_page =~ ~s(rel="next" href="/#{board.uri}/catalog/2.html")
    assert first_page =~ "Third thread"
    assert first_page =~ "Second thread"
    refute first_page =~ "First thread"
    assert second_page =~ "First thread"
    refute second_page =~ "Second thread"
    assert second_page =~ ~s(rel="prev" href="/#{board.uri}/catalog.html")
  end

  test "catalog page preserves sort and search across pagination", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")

    board =
      board_fixture(%{
        config_overrides: %{
          catalog_pagination: true,
          catalog_threads_per_page: 2
        }
      })

    for subject <- ["alpha one", "alpha two", "alpha three", "beta four"] do
      thread_fixture(board, %{subject: subject, body: subject})
    end

    page =
      conn
      |> get("/#{board.uri}/catalog.html?sort_by=reply:desc&search=alpha")
      |> html_response(200)

    assert page =~ ~s(id="search_field")
    assert page =~ ~s(value="alpha")
    assert page =~ ~s(<option selected value="reply:desc">Reply count</option>)
    assert page =~ ~s(href="/#{board.uri}/catalog/2.html)
    assert page =~ "search=alpha"
  end

  test "catalog page renders the distribution chrome shell", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")
    board = board_fixture(%{uri: "bant", title: "International Random"})
    thread_fixture(board, %{body: "First body", subject: "First thread"})

    page =
      conn
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    assert page =~ ~s(class="8chan vichan is-not-moderator theme-catalog active-catalog")
    assert page =~ ~s(data-stylesheet="yotsuba.css")
    assert page =~ ~s(href="/stylesheets/style.css)
    assert page =~ ~s(id="stylesheet" href="/stylesheets/yotsuba.css)
    assert page =~ "Return to Index"
    assert page =~ "Sort by:"
    assert page =~ ~s(id="Grid")
    assert page =~ "Tinyboard + vichan 5.2.2 +"
    assert page =~ ~s(href="https://github.com/eltanschauung/eirinchan-devel")
  end

  test "catalog page renders formatted body excerpts", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")
    board = board_fixture()
    thread_fixture(board, %{body: ">quoted\nsecond line"})

    page =
      conn
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    assert page =~ ~s(class="quote")
    assert page =~ "second line"
    assert page =~ "<br/>"
  end

  test "catalog cards expose filter metadata for name trip subject comment and flags", %{
    conn: conn
  } do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")

    board = board_fixture(%{uri: "catfilter", title: "Catalog Filter"})

    thread =
      thread_fixture(board, %{
        name: "Alice",
        subject: "Filter Subject",
        body: "Filter comment body"
      })

    Eirinchan.Repo.update_all(
      from(post in Eirinchan.Posts.Post, where: post.id == ^thread.id),
      set: [tripcode: "!trip", flag_codes: ["tr"], flag_alts: ["Turkey"]]
    )

    page =
      conn
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    assert page =~ ~s(data-board="#{board.uri}")
    assert page =~ ~s(data-id="#{PublicIds.public_id(thread)}")
    assert page =~ ~s(<div class="catalog-filter-meta" hidden>)
    assert page =~ ~s(<span class="name">Alice</span>)
    assert page =~ ~s(<span class="trip">!trip</span>)
    assert page =~ ~s(title="Turkey")
    assert page =~ ~s(data-flag-code="tr")

    {:ok, document} = Floki.parse_document(page)

    [aliases_json] = Floki.attribute(document, ".catalog-filter-meta img.flag", "data-flag-aliases")

    assert "Turkey" in Jason.decode!(aliases_json)

    assert page =~ ~s(<span class="subject">Filter Subject</span>)
    assert page =~ ~s(<div class="body">)
    assert page =~ "Filter comment body"
  end

  test "board page respects field disable flags and single-file selector mode", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          field_disable_name: true,
          field_disable_email: true,
          field_disable_subject: true,
          field_disable_password: true,
          max_images: 1
        }
      })

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    refute page =~ ~s(name="name")
    refute page =~ ~s(name="email")
    refute page =~ ~s(name="subject")
    refute page =~ ~s(name="password" placeholder="Password")
    assert page =~ ~s(name="file")
    refute page =~ ~s(name="files[]")
    assert Floki.find(Floki.parse_document!(page), "input[type=file][multiple]") == []
  end

  test "board page exposes multi-file selector when max_images is greater than one", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{max_images: 3}})

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert page =~ ~s(name="files[]")
    assert [_] = Floki.find(Floki.parse_document!(page), "input[type=file][multiple]")
  end

  test "board page renders user flag select with the configured default", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          user_flag: true,
          default_user_flag: "spc",
          user_flags: %{"sau" => "Sauce", "spc" => "Space"}
        }
      })

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.find(document, ~s(select[name="user_flag"])) != []
    assert Floki.find(document, ~s(option[value="spc"][selected])) != []
    assert page =~ "Sauce"
    assert page =~ "Space"
  end

  test "board page renders freeform user flag input when multiple_flags is enabled", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          user_flag: true,
          multiple_flags: true,
          default_user_flag: "country,sau",
          user_flags: %{"country" => "Country", "sau" => "Sauce", "spc" => "Space"}
        }
      })

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.find(document, ~s(input[name="user_flag"][type="text"])) != []
    assert page =~ "country,sau"
    assert Floki.find(document, ~s(select[name="user_flag"])) == []
  end

  test "board page renders a validated user flag cookie before JavaScript runs", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          user_flag: true,
          multiple_flags: true,
          default_user_flag: "country",
          user_flags: %{"meiling" => "Meiling", "tenshi" => "Tenshi"}
        }
      })

    page =
      conn
      |> put_req_cookie("eirinchan_user_flag", "country,meiling")
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.attribute(document, ~s(form#new-thread-form input[name="user_flag"]), "value") ==
             [
               "country,meiling"
             ]

    assert Floki.attribute(
             document,
             ~s(meta[name="eirinchan:user-flag-allowed-values"]),
             "content"
           ) == [~s(["country","meiling","tenshi","us"])]

    assert Floki.find(document, ~s(script[src*="/js/user-flag-preference.js"])) != []
  end

  test "boards without user flags do not load the preference client", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{user_flag: false}})

    page = conn |> get(~p"/#{board.uri}") |> html_response(200)

    refute page =~ "/js/user-flag-preference.js"
  end

  test "board page renders a no_country checkbox when country opt-out is enabled", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{country_flags: true, allow_no_country: true}})

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.find(document, ~s(input[name="no_country"][type="checkbox"])) != []
  end

  test "board page renders cite hooks that target the main post form", %{
    conn: conn
  } do
    board = board_fixture()
    thread = thread_fixture(board, %{body: "Thread body"})
    _reply = reply_fixture(board, thread, %{body: "Reply body"})

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.find(
             document,
             ~s(a[data-quick-reply-thread="#{PublicIds.public_id(thread)}"][data-quote-to])
           ) !=
             []

    assert Floki.find(document, ~s(form#new-thread-form[data-remember-stuff])) != []
    assert Floki.find(document, ~s(form#new-thread-form textarea[data-post-body])) != []
  end

  test "board page renders allowed OP tag choices", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{allowed_tags: %{"A" => "Anime", "M" => "Music"}}})

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.find(document, ~s(select[name="tag"])) != []
    assert page =~ "Anime"
    assert page =~ "Music"
  end

  test "board page does not expose raw html or capcode posting controls", %{conn: conn} do
    board = board_fixture()
    moderator = moderator_fixture()

    page =
      conn
      |> login_moderator(moderator)
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.find(document, ~s(input[name="capcode"])) == []
    assert Floki.find(document, ~s(input[name="raw"][type="checkbox"])) == []
  end

  test "board page renders antispam and captcha inputs when enabled", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          hidden_input_name: "hash",
          hidden_input_hash: "expected",
          antispam_question: "2+2?",
          captcha: %{enabled: true, provider: "recaptcha", expected_response: "ok"}
        }
      })

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.find(document, ~s(input[name="hash"][type="hidden"][value="expected"])) != []
    assert page =~ "2+2?"
    assert Floki.find(document, ~s(input[name="antispam_answer"])) != []
    assert Floki.find(document, ~s(input[name="g-recaptcha-response"])) != []
    assert Floki.find(document, ~s(input[name="g-recaptcha-response"][data-captcha-lazy])) != []
  end

  test "board page respects captcha mode for OP forms", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          captcha: %{enabled: true, provider: "native", mode: "op", challenge: "2 + 2 = ?"}
        }
      })

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert page =~ "2 + 2 = ?"
    assert Floki.find(Floki.parse_document!(page), ~s(input[name="captcha"])) != []
  end

  test "board page exposes rememberStuff hooks for the main post form", %{conn: conn} do
    board = board_fixture()
    _thread = thread_fixture(board)

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    document = Floki.parse_document!(page)

    assert Floki.find(
             document,
             ~s(form#new-thread-form[data-remember-stuff][data-draft-key="new"])
           ) != []
  end

  test "board pages trigger build-on-load index generation when configured", %{conn: conn} do
    alias Eirinchan.Build

    board = board_fixture(%{config_overrides: %{generation_strategy: "build_on_load"}})
    File.rm_rf!(Path.join(Build.board_root(), board.uri))

    page =
      conn
      |> get(~p"/#{board.uri}")
      |> html_response(200)

    assert page =~ "/#{board.uri}/ - #{board.title}"
    assert File.exists?(Path.join([Build.board_root(), board.uri, "index.html"]))
  end

  test "fileboard pages use filenames as thread titles when subjects are absent", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")
    board = board_fixture(%{config_overrides: %{fileboard: true, force_body_op: false}})

    conn
    |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
    |> post(~p"/#{board.uri}/post", %{
      "body" => ".",
      "file" => upload_fixture("notes.png", "hello"),
      "post" => "New Topic"
    })

    page =
      conn
      |> recycle()
      |> get("/#{board.uri}")
      |> html_response(200)

    catalog_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    assert page =~ "notes.png"
    assert page =~ "Fileboard: 1 file"
    assert catalog_page =~ "notes.png"
  end

  test "catalog cards expose full image paths for image hover", %{conn: conn} do
    :ok = Eirinchan.Themes.enable_page_theme("catalog")
    board = board_fixture()

    %{id: id} =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "hover me",
        "file" => upload_fixture("hover.png", "hover"),
        "json_response" => "1",
        "post" => "New Topic"
      })
      |> json_response(200)
      |> then(&%{id: &1["id"]})

    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)

    catalog_page =
      conn
      |> recycle()
      |> get("/#{board.uri}/catalog.html")
      |> html_response(200)

    assert catalog_page =~ ~s(data-fullimage="#{thread.file_path}")
  end

  test "board index renders watcher count and unread watch state", %{conn: conn} do
    board = board_fixture(%{uri: "watchboard", title: "Watch Board"})
    thread = thread_fixture(board, %{body: "Watcher thread"})
    _reply = reply_fixture(board, thread, %{body: "Unread reply"})
    token = browser_token("board-watch")

    assert {:ok, _watch} =
             ThreadWatcher.watch_thread(token, board.uri, thread.id, %{
               last_seen_post_id: thread.id
             })

    page =
      conn
      |> put_req_cookie("browser_token", token)
      |> get("/#{board.uri}")
      |> html_response(200)

    assert page =~ ~s(data-watcher-count="1")
    assert page =~ ~s(data-thread-id="#{PublicIds.public_id(thread)}")
    assert page =~ ~s(data-board="#{board.uri}")
    assert page =~ "data-thread-watch"
  end
end
