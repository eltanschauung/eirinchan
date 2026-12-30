defmodule EirinchanWeb.ManagePageControllerTest do
  use EirinchanWeb.ConnCase, async: false
  import Ecto.Query, only: [from: 2]

  alias Eirinchan.Bans
  alias Eirinchan.Feedback
  alias Eirinchan.Moderation
  alias Eirinchan.ModerationLog
  alias Eirinchan.Noticeboard
  alias Eirinchan.Posts.PublicIds
  alias Eirinchan.Repo

  test "browser login includes retry-after when concurrent admission is full", %{conn: conn} do
    :ets.delete_all_objects(:eirinchan_manage_login_throttle)

    moderator =
      moderator_fixture(%{username: "admission_test", password: "correct horse battery staple"})

    leases =
      for _ <- 1..1 do
        {:ok, lease} =
          Eirinchan.ManageLoginThrottle.acquire(moderator.username, conn.remote_ip, %{
            mod_login_max_attempts: 5
          })

        lease
      end

    try do
      denied =
        post(conn, "/manage/login/browser", %{
          "username" => moderator.username,
          "password" => "correct horse battery staple"
        })

      assert html_response(denied, 429) =~ "Too many login attempts."
      assert get_resp_header(denied, "retry-after") == ["1"]
    after
      Enum.each(leases, &Eirinchan.ManageLoginThrottle.release/1)
      :ets.delete_all_objects(:eirinchan_manage_login_throttle)
    end
  end

  test "login page renders and browser login redirects to the dashboard", %{conn: conn} do
    moderator = moderator_fixture(%{username: "admin", password: "correct horse battery staple"})
    _board = board_fixture(%{uri: "bant", title: "International Random"})

    login_page = conn |> get("/manage/login") |> html_response(200)
    refute login_page =~ "Moderator Login"
    assert login_page =~ ~s(name="username")
    assert login_page =~ ~s(name="password")
    assert login_page =~ ~s(value="Continue")
    assert login_page =~ ~s(class="boardlist")
    assert login_page =~ ~s(src="/main.js)
    assert login_page =~ ~s(src="/js/jquery.min.js)
    assert login_page =~ ~s(src="/js/options.js)

    conn =
      conn
      |> recycle()
      |> post("/manage/login/browser", %{
        "username" => moderator.username,
        "password" => "correct horse battery staple"
      })

    assert redirected_to(conn) == "/manage"

    dashboard =
      conn
      |> recycle()
      |> get("/manage")
      |> html_response(200)

    assert dashboard =~ "Signed in as"
    assert dashboard =~ "<title>Dashboard</title>"
    assert dashboard =~ moderator.username
    assert dashboard =~ "Report queue (0)"
    assert dashboard =~ "Feedback (0)"
    assert dashboard =~ "Ban appeals (0)"
    assert dashboard =~ ~s(href="/ukko">Overboard</a>)
    refute dashboard =~ ~s(href="/news">News</a>)
    assert dashboard =~ ~s(class="boardlist")
  end

  test "dashboard validation errors keep the Dashboard tab title", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})

    page =
      conn
      |> login_moderator(moderator)
      |> post("/manage/boards/browser", %{"uri" => "", "title" => ""})
      |> html_response(422)

    assert page =~ "<title>Dashboard</title>"
  end

  test "manage pages use the resolved automatic browser theme", %{conn: conn} do
    :ok = Eirinchan.Settings.persist_instance_config(%{primary_board_uri: "bant"})
    moderator = moderator_fixture(%{role: "admin"})

    board_fixture(%{
      uri: "bant",
      title: "International Random",
      config_overrides: %{default_theme: "yotsuba", default_theme_dark: "tomorrow"}
    })

    for {path, authenticated?} <- [
          {"/manage/login", false},
          {"/manage", true},
          {"/manage/feedback/browser", true}
        ] do
      request_conn =
        conn
        |> recycle()
        |> put_req_cookie("eirinchan_color_scheme", "dark")

      request_conn =
        if authenticated?, do: login_moderator(request_conn, moderator), else: request_conn

      page =
        request_conn
        |> get(path)
        |> html_response(200)

      assert page =~ ~s(id="stylesheet" href="/stylesheets/tomorrow.css)
      assert page =~ ~s(data-stylesheet="tomorrow.css")
      assert page =~ ~s(data-auto-theme-light-name="yotsuba")
      assert page =~ ~s(data-auto-theme-dark-name="tomorrow")
      assert page =~ ~s(href="/stylesheets/eirinchan-mod.css)
    end
  end

  test "feedback browser page renders the moderation queue", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})

    feedback = [
      {%{"body" => "Named and emailed", "name" => "Whale", "email" => "whale@example.test"},
       {203, 0, 113, 10}},
      {%{"body" => "Named only", "name" => "Onyx", "email" => " "}, {203, 0, 113, 11}},
      {%{"body" => "Emailed only", "name" => "", "email" => "onyx@example.test"},
       {203, 0, 113, 12}},
      {%{"body" => "Anonymous", "name" => " ", "email" => ""}, {203, 0, 113, 13}}
    ]

    Enum.each(feedback, fn {attrs, remote_ip} ->
      assert {:ok, _entry} =
               Feedback.create_feedback(attrs, remote_ip: remote_ip, store_ip: true)
    end)

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/feedback/browser")
      |> html_response(200)

    assert page =~ "Feedback"
    assert page =~ "Mark as Read"
    assert page =~ "Add Note"
    assert page =~ "Delete"

    document = Floki.parse_document!(page)

    report_for = fn body ->
      document
      |> Floki.find("div.report")
      |> Enum.find(fn report -> normalized_text(report) =~ body end)
    end

    submitter_for = fn body ->
      report = report_for.(body)
      assert report
      assert [submitter] = Floki.find(report, ".feedback-submitter")
      ip = submitter |> Floki.find(".feedback-submitter-ip") |> normalized_text()
      {submitter, ip}
    end

    {both, both_ip} = submitter_for.("Named and emailed")
    assert normalized_text(both) == "Submitted by: Whale whale@example.test #{both_ip}"
    assert Floki.find(both, ".feedback-submitter-name") != []
    assert Floki.find(both, ".feedback-submitter-email") != []

    {name_only, name_only_ip} = submitter_for.("Named only")
    assert normalized_text(name_only) == "Submitted by: Onyx #{name_only_ip}"
    assert Floki.find(name_only, ".feedback-submitter-name") != []
    assert Floki.find(name_only, ".feedback-submitter-email") == []

    {email_only, email_only_ip} = submitter_for.("Emailed only")
    assert normalized_text(email_only) == "Submitted by: onyx@example.test #{email_only_ip}"
    assert Floki.find(email_only, ".feedback-submitter-name") == []
    assert Floki.find(email_only, ".feedback-submitter-email") != []

    {anonymous, anonymous_ip} = submitter_for.("Anonymous")
    assert normalized_text(anonymous) == "Submitted by: #{anonymous_ip}"
    assert Floki.find(anonymous, ".feedback-submitter-name") == []
    assert Floki.find(anonymous, ".feedback-submitter-email") == []
  end

  test "recent posts browser links to noko50 when available", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "recentnoko", title: "Recent Noko"})

    with_instance_config(%{noko50_min: 1}, fn ->
      thread = thread_fixture(board, %{body: "OP"})
      reply = reply_fixture(board, thread, %{body: "Reply"})

      page =
        conn
        |> login_moderator(moderator)
        |> get("/manage/recent-posts/browser?board=#{board.uri}")
        |> html_response(200)

      assert page =~
               Eirinchan.ThreadPaths.thread_path(
                 board,
                 thread,
                 EirinchanWeb.BoardRuntime.board_config(board, nil),
                 noko50: true
               )

      assert page =~ "##{PublicIds.public_id(reply)}"
    end)
  end

  test "recent posts browser renders visible timestamps using the browser timezone cookie", %{
    conn: conn
  } do
    moderator = moderator_fixture(%{role: "admin"})

    board =
      board_fixture(%{
        uri: "recentzone#{System.unique_integer([:positive])}",
        title: "Recent Zone"
      })

    thread = thread_fixture(board, %{body: "Recent timezone"})
    inserted_at = ~U[2026-03-13 12:00:00Z]

    Repo.update_all(from(p in Eirinchan.Posts.Post, where: p.id == ^thread.id),
      set: [inserted_at: inserted_at]
    )

    page =
      conn
      |> put_req_cookie("timezone_offset", "-180")
      |> login_moderator(moderator)
      |> get("/manage/recent-posts/browser?board=#{board.uri}")
      |> html_response(200)

    assert page =~ "03/13/26 (Fri) 09:00:00"
    refute page =~ "03/13/26 (Fri) 12:00:00"
  end

  test "admin can clear stored post IPs", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture()
    thread = thread_fixture(board, %{ip_subnet: "203.0.113.9"})

    conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/null-post-ips/browser", %{})

    assert redirected_to(conn) == "/manage"
    assert Repo.get!(Eirinchan.Posts.Post, thread.id).ip_subnet == nil
  end

  test "report queue renders reporter ip and dismiss+ link", %{conn: conn} do
    with_instance_config(%{}, fn ->
      moderator = moderator_fixture(%{role: "admin"})
      board = board_fixture()
      thread = thread_fixture(board)

      report_conn =
        conn
        |> Map.put(:remote_ip, {198, 51, 100, 9})
        |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
        |> post("/#{board.uri}/post", %{
          "report_post_id" => Integer.to_string(PublicIds.public_id(thread)),
          "reason" => "spam",
          "json_response" => "1"
        })

      assert %{"report_id" => report_id} = json_response(report_conn, 200)

      page =
        conn
        |> recycle()
        |> login_moderator(moderator)
        |> get("/manage/reports/browser")
        |> html_response(200)

      assert page =~ "Reported by:"
      assert page =~ "/mod.php?/IP/198.51.100.9"
      assert page =~ "/mod.php?/reports/#{report_id}/dismiss&amp;all/"
      assert page =~ "Dismiss+"
    end)
  end

  test "browser login remains available before the first admin is created", %{conn: conn} do
    page = conn |> get("/manage/login") |> html_response(200)
    assert page =~ ~s(action="/manage/login/browser")
    assert page =~ ~s(name="username")
  end

  test "ban list browser page renders and unbans selected bans", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "bant"})

    {:ok, ban} =
      Bans.create_ban(%{
        board_id: board.id,
        mod_user_id: moderator.id,
        ip_subnet: "198.51.100.7",
        reason: "Spam"
      })

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/bans/browser")
      |> html_response(200)

    assert page =~ ~s(class="banform")
    assert page =~ "Unban selected"
    assert page =~ ~s(data-banlist-url="/manage/bans/browser.json")
    assert page =~ "IPAuth password"
    assert page =~ "/js/mod/ban-list.js"
    assert page =~ ~s(class="mod banlist-table" id="banlist")
    assert page =~ ~s(id="banlist-pagination-top")
    assert page =~ ~s(id="banlist-pagination-bottom")
    assert length(Regex.scan(~r/data-ban-pagination/, page)) == 2
    assert page =~ ~s(class="banlist-skeleton-row")
    assert page =~ ~s(id="banlist" aria-busy="true")
    refute page =~ ~s(class="banlist-table-wrap" hidden)
    assert page =~ ~s(data-ban-sort="mask")
    assert page =~ ~s(data-ban-sort="created")
    refute page =~ "/js/longtable/longtable.js"
    refute page =~ "/stylesheets/longtable/longtable.css"

    response =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> put_req_header("accept", "*/*")
      |> get("/manage/bans/browser.json")
      |> json_response(200)

    cloaked_ip = Eirinchan.IpCrypt.cloak_ip("198.51.100.7")
    rows = response["rows"]

    assert response["pagination"]["page"] == 1
    assert response["pagination"]["page_size"] == 50
    assert response["pagination"]["total_entries"] == 1

    assert Enum.any?(rows, fn row ->
             row["mask"] == cloaked_ip and row["reason"] == "Spam" and
               row["history_url"] == "/manage/ip/#{cloaked_ip}/browser" and
               row["edit_url"] == "/manage/bans/#{ban.id}/browser"
           end)

    conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/bans/browser", %{"ban_ids" => [Integer.to_string(ban.id)]})

    assert redirected_to(conn) == "/manage/bans/browser"
    refute Bans.get_ban(ban.id).active

    response_after =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/bans/browser.json")
      |> json_response(200)

    assert Enum.any?(response_after["rows"], fn row ->
             row["id"] == ban.id and row["active"] == false
           end)

    active_response =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/bans/browser.json?only_not_expired=1")
      |> json_response(200)

    refute Enum.any?(active_response["rows"], fn row -> row["id"] == ban.id end)
  end

  test "ban list paginates and filters the complete result set using the configured size", %{
    conn: conn
  } do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "pagedbans"})

    with_instance_config(%{"ban_list_page_size" => 2}, fn ->
      for {ip, reason} <- [
            {"198.51.100.10", "Needle one"},
            {"198.51.100.11", "Needle two"},
            {"198.51.100.12", "Other reason"}
          ] do
        {:ok, _ban} =
          Bans.create_ban(%{
            board_id: board.id,
            mod_user_id: moderator.id,
            ip_subnet: ip,
            reason: reason
          })
      end

      first_page =
        conn
        |> login_moderator(moderator)
        |> get("/manage/bans/browser.json")
        |> json_response(200)

      assert length(first_page["rows"]) == 2
      assert first_page["pagination"]["page_size"] == 2
      assert first_page["pagination"]["total_entries"] == 3
      assert first_page["pagination"]["total_pages"] == 2
      assert first_page["pagination"]["page_items"] == [1, 2]

      second_page =
        conn
        |> recycle()
        |> login_moderator(moderator)
        |> get("/manage/bans/browser.json?page=2")
        |> json_response(200)

      assert length(second_page["rows"]) == 1
      assert second_page["pagination"]["page"] == 2

      filtered =
        conn
        |> recycle()
        |> login_moderator(moderator)
        |> get("/manage/bans/browser.json?search=needle")
        |> json_response(200)

      assert length(filtered["rows"]) == 2
      assert filtered["pagination"]["total_entries"] == 2
      assert Enum.all?(filtered["rows"], &String.contains?(&1["reason"], "Needle"))

      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/bans/browser.json?page=3")
      |> json_response(404)
      |> then(&assert(&1["error"] == "not_found"))
    end)
  end

  test "ban browser page edits subnet bans by id", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "bant"})

    {:ok, ban} =
      Bans.create_ban(%{
        board_id: board.id,
        mod_user_id: moderator.id,
        ip_subnet: "198.51.100.0/24",
        reason: "range ban"
      })

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/bans/#{ban.id}/browser")
      |> html_response(200)

    assert page =~ "Ban ##{ban.id}"
    assert page =~ "198.51.100.0/24"
    assert page =~ ~s(action="/manage/bans/#{ban.id}/browser")

    conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/bans/#{ban.id}/browser", %{
        "ip_mask" => "198.51.100.0/24",
        "reason" => "updated range ban",
        "length" => "",
        "board" => board.uri
      })

    assert redirected_to(conn) == "/manage/bans/#{ban.id}/browser"
    assert Bans.get_ban(ban.id).reason == "updated range ban"
  end

  test "global ip history page renders posts notes bans and history sections", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "bant", title: "International Random"})
    thread = thread_fixture(board)

    Repo.update_all(from(p in Eirinchan.Posts.Post, where: p.id == ^thread.id),
      set: [ip_subnet: "198.51.100.7"]
    )

    {:ok, _note} =
      Moderation.add_ip_note("198.51.100.7", %{
        body: "watch this IP",
        mod_user_id: moderator.id
      })

    {:ok, _ban} =
      Bans.create_ban(%{
        board_id: nil,
        mod_user_id: moderator.id,
        ip_subnet: "198.51.100.7",
        reason: "range ban"
      })

    {:ok, _log} =
      ModerationLog.log_action(%{
        mod_user_id: moderator.id,
        actor_ip: "127.0.0.1",
        board_uri: board.uri,
        text: "Touched #{Eirinchan.IpCrypt.cloak_ip("198.51.100.7")}"
      })

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/ip/198.51.100.7/browser")
      |> html_response(200)

    assert page =~ ~s(<fieldset id="notes">)
    assert page =~ "watch this IP"
    assert page =~ ~s(<fieldset id="bans">)
    assert page =~ "range ban"
    assert page =~ ~s(<fieldset id="history">)
    assert page =~ "Touched 198.51.100.7"
    assert page =~ "/ bant / - International Random"
  end

  test "admin can update boardlist configuration from the dashboard", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-boardlist-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})
    _board = board_fixture(%{uri: "bant", title: "International Random"})

    dashboard =
      conn
      |> login_moderator(moderator)
      |> get("/manage")
      |> html_response(200)

    assert dashboard =~ "Boardlist Configuration"

    update_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/boardlist/browser", %{
        "boardlist_json" => """
        {
          "desktop": [
            ["bant"],
            {"Administration": "/manage/login"},
            {"Booru": "https://gyate.net", "TF2 {if tf2_display > 0}TF2 playercount: {tf2_display}/24": "https://kogasa.tf"},
            {"Home": "/"}
          ],
          "mobile": [
            ["bant"],
            {"Home": "/"}
          ]
        }
        """
      })

    assert redirected_to(update_conn) == "/manage/boardlist/browser"

    persisted = File.read!(path)
    assert persisted =~ "\"desktop\""
    assert persisted =~ "\"mobile\""
    assert persisted =~ "\"label\": \"Administration\""
    assert persisted =~ "\"href\": \"/manage/login\""
    assert persisted =~ "\"label\": \"bant\""
    assert persisted =~ "TF2 {if tf2_display > 0}TF2 playercount: {tf2_display}/24"
    assert persisted =~ "https://kogasa.tf"

    assert Eirinchan.Boardlist.encode_for_edit(Eirinchan.Boards.list_boards()) =~
             "\"Administration\""

    assert Eirinchan.Boardlist.encode_for_edit(Eirinchan.Boards.list_boards()) =~ "\"desktop\""
    assert Eirinchan.Boardlist.encode_for_edit(Eirinchan.Boards.list_boards()) =~ "\"mobile\""

    assert Eirinchan.Boardlist.encode_for_edit(Eirinchan.Boards.list_boards()) =~
             "TF2 {if tf2_display > 0}TF2 playercount: {tf2_display}/24"
  end

  test "admin can update dnsbl configuration from the dashboard", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(System.tmp_dir!(), "eirinchan-dnsbl-#{System.unique_integer([:positive])}.json")

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    dashboard =
      conn
      |> login_moderator(moderator)
      |> get("/manage")
      |> html_response(200)

    assert dashboard =~ "DNSBL Configuration"

    update_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/dnsbl/browser", %{
        "dnsbl_json" => """
        [
          ["rbl.efnetrbl.org", 4],
          {
            "lookup": "%.key.dnsbl.httpbl.org",
            "expectation": {"type": "httpbl", "max_days": 14, "min_threat": 5},
            "display_name": "dnsbl.httpbl.org"
          }
        ]
        """,
        "dnsbl_exceptions" => "203.0.113.9\n198.51.100.0/24"
      })

    assert redirected_to(update_conn) == "/manage/dnsbl/browser"

    persisted = File.read!(path)
    assert persisted =~ "\"dnsbl\""
    assert persisted =~ "\"rbl.efnetrbl.org\""
    assert persisted =~ "\"dnsbl.httpbl.org\""
    assert persisted =~ "\"dnsbl_exceptions\""
    assert persisted =~ "\"203.0.113.9\""
    assert persisted =~ "\"198.51.100.0/24\""
  end

  test "admin can update whale sticker configuration from the dashboard", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-stickers-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    dashboard =
      conn
      |> login_moderator(moderator)
      |> get("/manage")
      |> html_response(200)

    assert dashboard =~ "Configure stickers"

    update_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/stickers/browser", %{
        "stickers_json" => """
        [
          {"token": "gojo", "file": "gojo.png", "title": "gojo"},
          {"token": "whale", "file": "whale1.png", "title": "whale", "append_break": true}
        ]
        """
      })

    assert redirected_to(update_conn) == "/manage/stickers/browser"

    persisted = File.read!(path)
    assert persisted =~ "\"whalestickers\""
    assert persisted =~ "\"gojo.png\""
    assert persisted =~ "\"append_break\": true"
  end

  test "admin can update flags configuration from the dashboard", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(System.tmp_dir!(), "eirinchan-flags-#{System.unique_integer([:positive])}.json")

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    update_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/flags/browser", %{
        "country_flags" => "false",
        "allow_no_country" => "false",
        "country_flags_condensed" => "false",
        "country_flags_condensed_css" => "static/flags/flags.css",
        "display_flags" => "true",
        "uri_flags" => "static/flags/%s.png",
        "flag_style" => "width:16px;height:11px;",
        "user_flag" => "true",
        "multiple_flags" => "true",
        "default_user_flag" => "country",
        "user_flags_json" => ~s({"country":"Country","pisces":"Pisces","aquarius":"Aquarius"})
      })

    assert redirected_to(update_conn) == "/manage/flags/browser"

    persisted = File.read!(path)
    assert persisted =~ "\"uri_flags\": \"static/flags/%s.png\""
    assert persisted =~ "\"user_flag\": true"
    assert persisted =~ "\"multiple_flags\": true"
    assert persisted =~ "\"country\": \"Country\""
    assert persisted =~ "\"pisces\": \"Pisces\""
  end

  test "flags editor shows vichan defaults before overrides exist", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-flags-defaults-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/flags/browser")
      |> html_response(200)

    assert page =~ "Flags Configuration"
    assert page =~ "static/flags/%s.png"
    assert page =~ "width:16px;height:11px;"
    assert page =~ "Example user_flags:"
  end

  test "dashboard no longer links to a standalone faq editor", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})

    dashboard =
      conn
      |> login_moderator(moderator)
      |> get("/manage")
      |> html_response(200)

    refute dashboard =~ "FAQ Editor"
    assert dashboard =~ "Manage users"
    assert dashboard =~ "Manage themes"
    {users_index, _} = :binary.match(dashboard, "Manage users")
    {themes_index, _} = :binary.match(dashboard, "Manage themes")
    assert users_index < themes_index
  end

  test "staff changes require the acting moderator's password in the body", %{conn: conn} do
    admin = moderator_fixture(%{password: "actor test secret"})
    target = moderator_fixture(%{role: "mod", password: "target test secret"})
    session = login_moderator(conn, admin)
    url = "/manage/users/browser/#{target.id}"

    for path <- [url, url <> "/promote", url <> "/demote", "/manage/users/browser/new"] do
      assert post(session, path, %{}).status == 403
    end

    assert post(session, url, %{"current_password" => "target test secret", "delete" => "1"}).status == 403
    assert post(session, url <> "/promote?current_password=actor+test+secret", %{}).status == 403
    assert Moderation.get_user(target.id).role == "mod"
    assert post(session, url <> "/promote", %{"current_password" => "actor test secret"}).status == 302
    assert Moderation.get_user(target.id).role == "admin"
  end

  test "admin can manage users from the browser interface", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin", username: "admin"})
    board = board_fixture(%{title: "International Random"})
    target = moderator_fixture(%{role: "janitor", username: "helper"})

    users_page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/users/browser")
      |> html_response(200)

    assert users_page =~ "Manage users"
    assert users_page =~ "Create a new user"
    assert users_page =~ target.username
    assert users_page =~ ~s(name="current_password")
    assert users_page =~ ~s(action="/manage/users/browser/#{target.id}/promote")

    conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/users/browser/new", %{
        "current_password" => "correct horse battery staple",
        "username" => "newmod",
        "password" => "correct horse battery staple",
        "role" => "mod",
        "board_#{board.uri}" => "on"
      })

    assert redirected_to(conn) == "/manage/users/browser"

    created =
      Enum.find(
        Moderation.list_users(preload: [board_accesses: :board]),
        &(&1.username == "newmod")
      )

    assert created
    assert created.role == "mod"
    refute created.all_boards
    assert Moderation.board_access?(created, board)

    edit_page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/users/browser/#{created.id}")
      |> html_response(200)

    assert edit_page =~ "Edit user"
    assert edit_page =~ ~s(value="newmod")
    assert edit_page =~ ~s(name="current_password")

    conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/users/browser/#{created.id}", %{
        "current_password" => "correct horse battery staple",
        "username" => "renamedmod",
        "password" => "",
        "allboards" => "on"
      })

    assert redirected_to(conn) == "/manage/users/browser"

    updated = Moderation.get_user(created.id)
    assert updated.username == "renamedmod"
    assert updated.all_boards

    conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/users/browser/#{created.id}/demote", %{"current_password" => "correct horse battery staple"})

    assert redirected_to(conn) == "/manage/users/browser"
    assert Moderation.get_user(created.id).role == "janitor"

    conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/users/browser/#{created.id}/promote", %{"current_password" => "correct horse battery staple"})

    assert redirected_to(conn) == "/manage/users/browser"
    assert Moderation.get_user(created.id).role == "mod"
  end

  test "admin password validation renders the minimum length", %{conn: conn} do
    admin = moderator_fixture(%{role: "admin", username: "passwordadmin"})
    janitor = moderator_fixture(%{role: "janitor", username: "passwordjanitor"})

    response =
      conn
      |> login_moderator(admin)
      |> post("/manage/users/browser/#{janitor.id}", %{
        "current_password" => "correct horse battery staple",
        "username" => janitor.username,
        "password" => "short"
      })
      |> html_response(422)

    assert response =~ "password should be at least 12 character(s)"
    refute response =~ "%{count}"
  end

  test "moderator can list users but janitor cannot", %{conn: conn} do
    moderator = moderator_fixture(%{role: "mod"})
    janitor = moderator_fixture(%{role: "janitor"})

    mod_page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/users/browser")
      |> html_response(200)

    assert mod_page =~ "Manage users"

    forbidden_conn =
      conn
      |> recycle()
      |> login_moderator(janitor)
      |> get("/manage/users/browser")

    assert html_response(forbidden_conn, 403) =~ "Administrator access required."
  end

  test "dashboard visibility follows vichan role split", %{conn: conn} do
    moderator = moderator_fixture(%{role: "mod"})
    janitor = moderator_fixture(%{role: "janitor"})

    mod_dashboard =
      conn
      |> login_moderator(moderator)
      |> get("/manage")
      |> html_response(200)

    assert mod_dashboard =~ ~s(href="/manage/users/browser")
    refute mod_dashboard =~ ~s(href="/manage/themes/browser")
    refute mod_dashboard =~ ~s(href="/manage/announcement/browser")
    assert mod_dashboard =~ ~s(href="/manage/pages/browser")

    janitor_dashboard =
      conn
      |> recycle()
      |> login_moderator(janitor)
      |> get("/manage")
      |> html_response(200)

    refute janitor_dashboard =~ ~s(href="/manage/users/browser")
    refute janitor_dashboard =~ ~s(href="/manage/announcement/browser")
    refute janitor_dashboard =~ ~s(href="/manage/pages/browser")
  end

  test "lower roles cannot read or replace raw board configuration", %{conn: conn} do
    secret = "runtime-secret-#{System.unique_integer([:positive])}"

    board =
      board_fixture(%{
        config_overrides: %{"private_runtime_value" => secret, "force_body" => true}
      })

    actors =
      for role <- ["mod", "janitor"] do
        moderator_fixture(%{role: role}) |> grant_board_access_fixture(board)
      end

    for actor <- actors do
      read_conn =
        conn
        |> recycle()
        |> login_moderator(actor)
        |> get("/manage/boards/#{board.uri}/config/browser")

      response = html_response(read_conn, 403)
      assert response =~ "Administrator access required."
      refute response =~ secret

      update_conn =
        conn
        |> recycle()
        |> login_moderator(actor)
        |> patch("/manage/boards/#{board.uri}/config/browser", %{
          "config_json" => Jason.encode!(%{"private_runtime_value" => "replaced"})
        })

      update_response = html_response(update_conn, 403)
      assert update_response =~ "Administrator access required."
      refute update_response =~ secret
    end

    stored_board = Eirinchan.Boards.get_board_by_uri(board.uri)
    assert stored_board.config_overrides["private_runtime_value"] == secret
    assert stored_board.config_overrides["force_body"]
  end

  test "dnsbl editor shows vichan defaults before overrides exist", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-dnsbl-defaults-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/dnsbl/browser")
      |> html_response(200)

    assert page =~ "rbl.efnetrbl.org"
    assert page =~ "127.0.0.1"
  end

  test "browser dashboard redirects to login when admin exists but session is missing", %{
    conn: conn
  } do
    _moderator = moderator_fixture(%{role: "admin"})

    conn = get(conn, "/manage")

    assert redirected_to(conn) == "/manage/login"
  end

  test "browser logout redirects back to the current site page when referer is same-host", %{
    conn: conn
  } do
    moderator = moderator_fixture(%{role: "admin"})

    conn =
      conn
      |> login_moderator(moderator)
      |> put_req_header("referer", "http://www.example.com/bant/res/312650-sage+50.html?foo=1")
      |> delete("/manage/logout/browser")

    assert redirected_to(conn) == "/bant/res/312650-sage+50.html?foo=1"
  end

  test "browser logout falls back to login when referer is external", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})

    conn =
      conn
      |> login_moderator(moderator)
      |> put_req_header("referer", "https://evil.example/bant/res/312650-sage+50.html")
      |> delete("/manage/logout/browser")

    assert redirected_to(conn) == "/manage/login"
  end

  test "admin browser dashboard creates boards", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    uri = "tea#{System.unique_integer([:positive])}"

    conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/boards/browser", %{"uri" => uri, "title" => "Tea", "subtitle" => "Board"})

    assert redirected_to(conn) == "/#{uri}"

    board_page =
      conn
      |> recycle()
      |> get("/#{uri}")
      |> html_response(200)

    assert board_page =~ "/#{uri}/ - Tea"
    assert board_page =~ ~s(name="eirinchan:active-page" content="index")
    assert board_page =~ ~s(name="eirinchan:board-name" content="#{uri}")
    assert board_page =~ ~s(src="/main.js)
  end

  test "admin browser dashboard updates and deletes boards", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})

    board =
      board_fixture(%{
        uri: "tea#{System.unique_integer([:positive])}",
        title: "Tea",
        subtitle: "Board"
      })

    update_conn =
      conn
      |> login_moderator(moderator)
      |> patch("/manage/boards/#{board.uri}/browser", %{
        "title" => "Tea Time",
        "subtitle" => "Updated"
      })

    assert redirected_to(update_conn) == "/manage"

    dashboard =
      update_conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage")
      |> html_response(200)

    assert dashboard =~ "Tea Time"
    assert dashboard =~ "Updated"
    assert dashboard =~ ~s(class="mod-boards-fieldset")
    assert dashboard =~ ~s(class="mod-link-button">[rebuild]</button>)
    assert dashboard =~ ~s(class="mod-link-button">[delete board]</button>)
    refute dashboard =~ "Rebuild board"
    refute dashboard =~ "Delete board"

    {config_index, _} = :binary.match(dashboard, ">config</a>")
    {rebuild_index, _} = :binary.match(dashboard, ">[rebuild]</button>")
    {delete_index, _} = :binary.match(dashboard, ">[delete board]</button>")

    assert config_index < rebuild_index
    assert rebuild_index < delete_index

    delete_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> delete("/manage/boards/#{board.uri}/browser")

    assert redirected_to(delete_conn) == "/manage"
    refute Eirinchan.Boards.get_board_by_uri(board.uri)
  end

  test "browser dashboard can rebuild accessible boards", %{conn: conn} do
    alias Eirinchan.Build
    alias Eirinchan.Posts
    alias Eirinchan.Posts.PublicIds
    alias Eirinchan.Runtime.Config

    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{config_overrides: %{generation_strategy: "defer"}})
    File.rm_rf!(Path.join(Build.board_root(), board.uri))
    config = Config.compose(nil, %{}, board.config_overrides, request_host: "example.test")

    assert {:ok, thread, _meta} =
             Posts.create_post(
               board,
               %{
                 "body" => "Deferred body",
                 "subject" => "Deferred subject",
                 "post" => "New Topic"
               },
               config: config,
               request: %{referer: "http://example.test/#{board.uri}/index.html"}
             )

    refute File.exists?(
             Path.join([
               Build.board_root(),
               board.uri,
               "res",
               "#{PublicIds.public_id(thread)}.html"
             ])
           )

    rebuild_conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/boards/#{board.uri}/browser/rebuild")

    assert redirected_to(rebuild_conn) == "/manage"

    assert File.exists?(
             Path.join([
               Build.board_root(),
               board.uri,
               "res",
               "#{PublicIds.public_id(thread)}.html"
             ])
           )
  end

  test "browser announcement management updates the global message", %{
    conn: conn
  } do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-global-message-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    create_conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/announcement/browser", %{
        "editor" => "global_message",
        "body" => "Important notice"
      })

    assert redirected_to(create_conn) == "/manage/announcement/browser"

    message_page =
      create_conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/announcement/browser")
      |> html_response(200)

    assert message_page =~ "Global Message"
    assert message_page =~ "Important notice"

    update_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/announcement/browser", %{
        "editor" => "global_message",
        "body" => "Important notice updated"
      })

    assert redirected_to(update_conn) == "/manage/announcement/browser"

    message_page =
      update_conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/announcement/browser")
      |> html_response(200)

    assert message_page =~ "Important notice updated"
    assert message_page =~ "Important notice"

    home_page =
      update_conn
      |> recycle()
      |> get("/")
      |> html_response(200)

    assert home_page =~ "Recent Posts"
    assert home_page =~ "Stats"

    delete_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> delete("/manage/announcement/browser")

    assert redirected_to(delete_conn) == "/manage/announcement/browser"
    persisted = File.read!(path)
    refute persisted =~ "\"global_message\":\"Important notice updated\""
  end

  test "announcement editor uses configured blotter limit without editable limit field", %{
    conn: conn
  } do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-announcement-limit-#{System.unique_integer([:positive])}.json"
      )

    File.write!(path, "{}")
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/announcement/browser")
      |> html_response(200)

    assert page =~ "The public blotter preview shows the first 10 entries"
    refute page =~ ~s(name="limit")
  end

  test "announcement editor preserves blotter row order and button label template", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-announcement-blotter-#{System.unique_integer([:positive])}.json"
      )

    File.write!(path, "{}")
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/announcement/browser", %{
        "editor" => "news_blotter",
        "button_label" => "View News - {date}",
        "entries" => %{
          "0" => %{"date" => "03/19/2026", "message" => "Newest"},
          "1" => %{"date" => "03/10/26", "message" => "Older"}
        }
      })

    assert redirected_to(conn) == "/manage/announcement/browser"

    page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/announcement/browser")
      |> html_response(200)

    assert page =~ ~s(name="button_label" value="View News - {date}")
    assert page =~ "[View News - 03/19/2026]"
    assert page =~ "Newest"
    assert page =~ "Older"
    assert page =~ ~r/03\/19\/2026.*03\/10\/26/s
  end

  test "announcement preview sanitizes dangerous global message html", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-global-message-sanitize-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/announcement/browser", %{
        "editor" => "global_message",
        "body" =>
          ~s|<script>alert(1)</script><a href="javascript:alert(1)" onclick="alert(1)">notice</a>|
      })

    page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/announcement/browser")
      |> html_response(200)

    refute page =~ "<script>alert(1)</script>"
    refute String.contains?(page, "href=\"javascript:alert(1)\"")

    assert page =~
             "<textarea name=\"body\" rows=\"6\">&lt;script&gt;alert(1)&lt;/script&gt;&lt;a href=&quot;javascript:alert(1)&quot; onclick=&quot;alert(1)&quot;&gt;notice&lt;/a&gt;</textarea>"
  end

  test "announcement preview preserves bold, italics, and escaped newlines", %{conn: conn} do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-global-message-format-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})

    conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/announcement/browser", %{
        "editor" => "global_message",
        "body" => "PPH: <b>7</b>\\n<i>italic</i>"
      })

    page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/announcement/browser")
      |> html_response(200)

    refute page =~ "PPH: <b>7</b><br /><i>italic</i>"

    assert page =~
             ~s(<textarea name="body" rows="6">PPH: &lt;b&gt;7&lt;/b&gt;\\n&lt;i&gt;italic&lt;/i&gt;</textarea>)
  end

  test "announcement preview resolves users and aggregate posts-per-hour placeholders", %{
    conn: conn
  } do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-global-message-stats-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "annstats", title: "Announcement Stats"})
    thread = thread_fixture(board)
    _reply = reply_fixture(board, thread)

    conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/announcement/browser", %{
        "editor" => "global_message",
        "body" =>
          "This software is receiving updates again;\\n<i>Visitors in the last 10 minutes: {stats.users_10minutes}\\nPPH: {stats.posts_perhour}</i>"
      })

    page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/announcement/browser")
      |> html_response(200)

    refute page =~ "Visitors in the last 10 minutes: 1"
    refute page =~ "PPH: 2"

    assert page =~
             ~s(<textarea name="body" rows="6">This software is receiving updates again;\\n&lt;i&gt;Visitors in the last 10 minutes: {stats.users_10minutes}\\nPPH: {stats.posts_perhour}&lt;/i&gt;</textarea>)
  end

  test "browser custom page management creates, updates, and deletes pages", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})

    create_conn =
      conn
      |> login_moderator(moderator)
      |> post("/manage/pages/browser", %{
        "slug" => "rules",
        "title" => "Rules",
        "body" => "Be civil"
      })

    assert redirected_to(create_conn) == "/manage/pages/browser"

    pages_page =
      create_conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/pages/browser")
      |> html_response(200)

    assert pages_page =~ "Manage Custom Pages"
    assert pages_page =~ "Rules"
    assert pages_page =~ "Be civil"
    assert length(Regex.scan(~r/Be civil/, pages_page)) == 1

    [page] = Eirinchan.CustomPages.list_pages()

    update_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/pages/browser/#{page.id}", %{
        "slug" => "rules",
        "title" => "Board Rules",
        "body" => "Still be civil"
      })

    assert redirected_to(update_conn) == "/manage/pages/browser"

    public_page =
      update_conn
      |> recycle()
      |> get("/rules")
      |> html_response(200)

    assert public_page =~ "Board Rules"
    assert public_page =~ "Still be civil"

    manage_pages =
      update_conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/pages/browser")
      |> html_response(200)

    assert manage_pages =~ ~s(href="/rules")

    delete_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> delete("/manage/pages/browser/#{page.id}")

    assert redirected_to(delete_conn) == "/manage/pages/browser"
    assert Eirinchan.CustomPages.list_pages() == []
  end

  test "home is reserved for RecentPosts and never appears in the custom-page editor", %{
    conn: conn
  } do
    moderator = moderator_fixture(%{role: "admin"})

    invalid_create =
      conn
      |> login_moderator(moderator)
      |> post("/manage/pages/browser", %{
        "slug" => "home",
        "title" => "Wrong editor",
        "body" => "Must not save"
      })

    assert html_response(invalid_create, 422) =~ "reserved for the RecentPosts theme"
    refute Eirinchan.CustomPages.get_page_by_slug("home")

    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Eirinchan.Repo.insert_all(Eirinchan.CustomPages.Page, [
      %{
        slug: "home",
        title: "Legacy home",
        body: "Legacy body",
        mod_user_id: moderator.id,
        inserted_at: now,
        updated_at: now
      }
    ])

    editor =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/pages/browser")
      |> html_response(200)

    refute editor =~ "Legacy home"
    refute editor =~ "Legacy body"
  end

  test "browser recent posts page filters by board, query, and ip", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "tea#{System.unique_integer([:positive])}", title: "Tea"})

    other_board =
      board_fixture(%{uri: "meta#{System.unique_integer([:positive])}", title: "Meta"})

    {:ok, matching_post, _meta} =
      Eirinchan.Posts.create_post(
        board,
        %{"body" => "green leaf", "subject" => "teaware", "post" => "New Topic"},
        config: Eirinchan.Runtime.Config.compose(nil, %{}, board.config_overrides),
        request: %{
          referer: "http://example.test/#{board.uri}/index.html",
          remote_ip: {198, 51, 100, 7}
        }
      )

    {:ok, other_post, _meta} =
      Eirinchan.Posts.create_post(
        other_board,
        %{"body" => "other board", "subject" => "meta", "post" => "New Topic"},
        config: Eirinchan.Runtime.Config.compose(nil, %{}, other_board.config_overrides),
        request: %{
          referer: "http://example.test/#{other_board.uri}/index.html",
          remote_ip: {203, 0, 113, 9}
        }
      )

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/recent-posts/browser", %{
        "board" => board.uri,
        "query" => "leaf",
        "ip" => "198.51.100.7",
        "limit" => "10"
      })
      |> html_response(200)

    assert page =~ "Recent Posts"
    assert page =~ ~s|src="#{EirinchanWeb.Layouts.versioned_javascript("/main.js", nil)}"|
    assert page =~ ~s(src="/js/mod/recent-posts.js")
    assert page =~ ~s(class="post-wrapper")
    assert page =~ ~s(class="eita-link")
    assert page =~ ~s(class="thread")
    assert page =~ ~s(class="post op")
    assert page =~ ~s(class="controls op")
    assert page =~ "Next 10 posts"
    assert page =~ "last="
    assert page =~ Integer.to_string(PublicIds.public_id(matching_post))
    assert page =~ "green leaf"
    refute page =~ ~s(id="op_#{other_post.id}")
  end

  test "browser recent posts page preserves manage shell JS for secure file controls", %{
    conn: conn
  } do
    moderator = moderator_fixture(%{role: "admin"})

    board =
      board_fixture(%{
        uri: "recentfiles#{System.unique_integer([:positive])}",
        title: "Recent Files"
      })

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "body" => "file thread",
        "files" => [
          upload_fixture("first.png", "first"),
          upload_fixture("second.gif", "second")
        ],
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => thread_id} = json_response(create_conn, 200)
    assert {:ok, thread} = Eirinchan.Posts.get_post(board, thread_id)
    public_id = PublicIds.public_id(thread)

    page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/recent-posts/browser", %{"board" => board.uri, "limit" => "25"})
      |> html_response(200)

    assert page =~ ~s|src="#{EirinchanWeb.Layouts.versioned_javascript("/main.js", nil)}"|
    assert page =~ ~s(src="/js/mod/recent-posts.js")
    assert page =~ ~s(data-secure-href="/mod.php?/#{board.uri}/deletefile/#{public_id}/1/)
    assert page =~ ~s(data-secure-href="/mod.php?/#{board.uri}/spoiler/#{public_id}/1/)
  end

  test "browser dashboard exposes global report queue and ban appeals management", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "tea#{System.unique_integer([:positive])}", title: "Tea"})
    thread = thread_fixture(board, %{body: "Thread body"})

    report_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "report_post_id" => Integer.to_string(PublicIds.public_id(thread)),
        "reason" => "Spam",
        "json_response" => "1"
      })

    assert %{"report_id" => report_id} = json_response(report_conn, 200)

    {:ok, ban} =
      Eirinchan.Bans.create_ban(%{
        board_id: board.id,
        mod_user_id: moderator.id,
        ip_subnet: "198.51.100.0/24"
      })

    {:ok, appeal} = Eirinchan.Bans.create_appeal(ban.id, %{body: "Please review"})

    dashboard =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage")
      |> html_response(200)

    assert dashboard =~ "Report queue (1)"
    assert dashboard =~ "Ban appeals (1)"
    refute dashboard =~ "[reports]"
    refute dashboard =~ "[appeals]"

    reports_page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/reports/browser")
      |> html_response(200)

    assert reports_page =~ "Report queue (1)"
    assert reports_page =~ "Spam"
    assert reports_page =~ "/#{board.uri}/"
    assert reports_page =~ ~s(class="report")
    assert reports_page =~ ~s(class="post-wrapper")
    assert reports_page =~ ~s(class="post op")
    assert reports_page =~ "/mod.php?/reports/#{report_id}/dismiss/"
    assert reports_page =~ ~s(class="controls op")

    dismiss_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> delete("/manage/reports/browser/#{report_id}")

    assert redirected_to(dismiss_conn) == "/manage/reports/browser"

    appeals_page =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> get("/manage/ban-appeals/browser")
      |> html_response(200)

    assert appeals_page =~ "Ban appeals (1)"
    assert appeals_page =~ "Please review"
    assert appeals_page =~ "/#{board.uri}/"
    assert appeals_page =~ "IP:"
    assert appeals_page =~ ~s(class="ip-link")
    assert appeals_page =~ ~s(style="margin:0;")
    assert appeals_page =~ ~s(href="/mod.php?/IP/198.51.100.0")
    assert appeals_page =~ "[198.51.100.0/24]"
    assert appeals_page =~ "Ban reason: None"
    assert appeals_page =~ "Unban range"
    assert appeals_page =~ "Reject Appeal"

    resolve_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/ban-appeals/browser/#{appeal.id}", %{
        "status" => "resolved",
        "resolution_note" => "Reviewed in browser"
      })

    assert redirected_to(resolve_conn) == "/manage/ban-appeals/browser"
  end

  test "browser ban form uses vichan-style length input and accepts compact durations", %{
    conn: conn
  } do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "tea#{System.unique_integer([:positive])}", title: "Tea"})

    other_board =
      board_fixture(%{uri: "leaf#{System.unique_integer([:positive])}", title: "Leaf"})

    thread = thread_fixture(board, %{body: "Thread body", ip_subnet: "198.51.100.7"})

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/boards/#{board.uri}/posts/#{PublicIds.public_id(thread)}/ban/browser")
      |> html_response(200)

    assert page =~ ~s(name="ip")
    assert page =~ ~s(name="public_message")
    assert page =~ "USER WAS BANNED FOR THIS POST"
    assert page =~ ~s(name="length")
    assert page =~ "2d1h30m"
    assert page =~ ~s(id="ban-allboards")
    assert page =~ ~s(id="ban-board-#{board.uri}")
    assert page =~ ~s(id="ban-board-#{other_board.uri}")
    refute page =~ "Expires At"

    {:ok, _} =
      Eirinchan.Reports.create_report(board, %{post_id: thread.public_id, reason: "Spam"})

    create_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/boards/#{board.uri}/posts/#{PublicIds.public_id(thread)}/ban/browser", %{
        "ip" => "198.51.100.0/24",
        "reason" => "Spam",
        "length" => "1h",
        "board" => board.uri
      })

    assert redirected_to(create_conn) == "/#{board.uri}/res/#{PublicIds.public_id(thread)}.html"

    assert Eirinchan.Reports.list_reports(board) == []
    [ban] = Eirinchan.Bans.list_bans(board_id: board.id)
    assert ban.ip_subnet == "198.51.100.0/24"
    assert DateTime.diff(ban.expires_at, DateTime.utc_now(), :second) in 3598..3602
  end

  test "post ban form keeps the raw target out of HTML and accepts its cloak", %{conn: conn} do
    with_instance_config(%{"ipcrypt_key" => "ban-browser-test-key"}, fn ->
      moderator = moderator_fixture(%{role: "admin"})
      board = board_fixture(%{uri: "cloakban#{System.unique_integer([:positive])}"})
      thread = thread_fixture(board, %{ip_subnet: "198.51.100.7"})
      post_id = PublicIds.public_id(thread)

      page =
        conn
        |> login_moderator(moderator)
        |> get("/manage/boards/#{board.uri}/posts/#{post_id}/ban/browser")
        |> html_response(200)

      assert [_, cloak] = Regex.run(~r/name="ip"[^>]*value="([^"]+)"/, page)
      assert page =~ ~s(name="ip" id="ip" size="30" maxlength="128")
      assert Eirinchan.IpCrypt.uncloak_ip(cloak) == "198.51.100.7"
      refute page =~ "198.51.100.7"

      create_conn =
        conn
        |> recycle()
        |> login_moderator(moderator)
        |> post("/manage/boards/#{board.uri}/posts/#{post_id}/ban/browser", %{
          "ip" => cloak,
          "reason" => "Cloaked target",
          "board" => board.uri
        })

      assert redirected_to(create_conn) == "/#{board.uri}/res/#{post_id}.html"
      assert [%{ip_subnet: "198.51.100.7"}] = Bans.list_bans(board_id: board.id)
    end)
  end

  test "browser ban routes enforce the ban capability", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board, %{ip_subnet: "198.51.100.7"})
    janitor = moderator_fixture(%{role: "janitor"}) |> grant_board_access_fixture(board)
    post_id = PublicIds.public_id(thread)

    page_conn =
      conn
      |> login_moderator(janitor)
      |> get("/manage/boards/#{board.uri}/posts/#{post_id}/ban/browser")

    assert html_response(page_conn, 403) =~ "Ban permission and board access required."

    create_conn =
      conn
      |> recycle()
      |> login_moderator(janitor)
      |> post("/manage/boards/#{board.uri}/posts/#{post_id}/ban/browser", %{
        "ip" => "198.51.100.7",
        "reason" => "Not permitted",
        "board" => board.uri
      })

    assert html_response(create_conn, 403) =~ "Ban permission and board access required."
    assert Eirinchan.Bans.list_bans(board_id: board.id) == []
  end

  test "board moderators cannot create global bans", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board, %{ip_subnet: "198.51.100.7"})
    moderator = moderator_fixture(%{role: "mod"}) |> grant_board_access_fixture(board)
    post_id = PublicIds.public_id(thread)

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/boards/#{board.uri}/posts/#{post_id}/ban/browser")
      |> html_response(200)

    refute page =~ ~s(id="ban-allboards")

    forbidden_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/boards/#{board.uri}/posts/#{post_id}/ban/browser", %{
        "ip" => "198.51.100.7",
        "reason" => "Must remain scoped",
        "board" => "*"
      })

    assert html_response(forbidden_conn, 403) =~ "board access required"
    assert Bans.list_bans() == []

    allowed_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/boards/#{board.uri}/posts/#{post_id}/ban/browser", %{
        "ip" => "198.51.100.7",
        "reason" => "Board-scoped ban",
        "board" => board.uri
      })

    assert redirected_to(allowed_conn) == "/#{board.uri}/res/#{post_id}.html"
    assert [%{board_id: board_id}] = Bans.list_bans()
    assert board_id == board.id
  end

  test "board moderators cannot promote modify or deactivate global bans", %{conn: conn} do
    board = board_fixture()
    moderator = moderator_fixture(%{role: "mod"}) |> grant_board_access_fixture(board)

    {:ok, board_ban} =
      Bans.create_ban(%{
        board_id: board.id,
        mod_user_id: moderator.id,
        ip_subnet: "198.51.100.7",
        reason: "Board ban"
      })

    {:ok, global_ban} =
      Bans.create_ban(%{
        board_id: nil,
        mod_user_id: moderator.id,
        ip_subnet: "203.0.113.9",
        reason: "Global ban"
      })

    promote_conn =
      conn
      |> login_moderator(moderator)
      |> patch("/manage/bans/#{board_ban.id}/browser", %{
        "board" => "*",
        "ip_mask" => board_ban.ip_subnet,
        "reason" => "Promoted"
      })

    assert html_response(promote_conn, 403) =~ "Board access required"
    assert Bans.get_ban(board_ban.id).board_id == board.id

    update_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/bans/#{global_ban.id}/browser", %{
        "board" => board.uri,
        "ip_mask" => global_ban.ip_subnet,
        "reason" => "Modified"
      })

    assert html_response(update_conn, 403) =~ "Board access required"
    assert Bans.get_ban(global_ban.id).reason == "Global ban"

    delete_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> delete("/manage/bans/#{global_ban.id}/browser")

    assert html_response(delete_conn, 403) =~ "Board access required"
    assert Bans.get_ban(global_ban.id).active

    bulk_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/bans/browser", %{
        "action" => "unban",
        "ban_ids" => [Integer.to_string(global_ban.id)]
      })

    assert html_response(bulk_conn, 403) =~
             "Administrator access is required to manage global bans."

    assert Bans.get_ban(global_ban.id).active
  end

  test "browser post ban can attach the public ban message to the post", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "banmsg#{System.unique_integer([:positive])}", title: "Ban Msg"})
    thread = thread_fixture(board, %{body: "Thread body", ip_subnet: "198.51.100.7"})

    create_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> post("/manage/boards/#{board.uri}/posts/#{PublicIds.public_id(thread)}/ban/browser", %{
        "ip" => "198.51.100.7",
        "reason" => "Spam",
        "length" => "",
        "board" => board.uri,
        "public_message" => "1",
        "message" => "USER WAS BANNED FOR THIS POST"
      })

    assert redirected_to(create_conn) == "/#{board.uri}/res/#{PublicIds.public_id(thread)}.html"

    {:ok, updated_thread} = Eirinchan.Posts.get_post(board, PublicIds.public_id(thread))

    assert updated_thread.body =~
             "&lt;tinyboard ban message>USER WAS BANNED FOR THIS POST&lt;/tinyboard&gt;"
  end

  test "browser IP history page supports notes and delete-by-ip actions", %{conn: conn} do
    with_instance_config(%{}, fn ->
      moderator = moderator_fixture(%{role: "admin"})
      board = board_fixture(%{uri: "tea#{System.unique_integer([:positive])}", title: "Tea"})

      {:ok, thread, _meta} =
        Eirinchan.Posts.create_post(
          board,
          %{"body" => "green leaf", "subject" => "teaware", "post" => "New Topic"},
          config: Eirinchan.Runtime.Config.compose(nil, %{}, board.config_overrides),
          request: %{
            referer: "http://example.test/#{board.uri}/index.html",
            remote_ip: {198, 51, 100, 7}
          }
        )

      page =
        conn
        |> login_moderator(moderator)
        |> get("/manage/boards/#{board.uri}/ip/198.51.100.7/browser")
        |> html_response(200)

      assert page =~ "IP History: 198.51.100.7"
      assert page =~ "green leaf"

      note_conn =
        conn
        |> recycle()
        |> login_moderator(moderator)
        |> post("/manage/boards/#{board.uri}/ip/198.51.100.7/browser/notes", %{
          "body" => "Watch this IP"
        })

      assert redirected_to(note_conn) == "/manage/boards/#{board.uri}/ip/198.51.100.7/browser"

      note = hd(Eirinchan.Moderation.list_ip_notes("198.51.100.7", board_id: board.id))

      update_conn =
        conn
        |> recycle()
        |> login_moderator(moderator)
        |> patch("/manage/boards/#{board.uri}/ip/198.51.100.7/browser/notes/#{note.id}", %{
          "body" => "Updated note"
        })

      assert redirected_to(update_conn) == "/manage/boards/#{board.uri}/ip/198.51.100.7/browser"

      delete_posts_conn =
        conn
        |> recycle()
        |> login_moderator(moderator)
        |> delete("/manage/boards/#{board.uri}/ip/198.51.100.7/browser/posts")

      assert redirected_to(delete_posts_conn) ==
               "/manage/boards/#{board.uri}/ip/198.51.100.7/browser"

      refute Eirinchan.Repo.get(Eirinchan.Posts.Post, thread.id)
    end)
  end

  test "moderation pages cloak visible ip values when ipcrypt is enabled", %{conn: conn} do
    with_instance_config(%{"ipcrypt_key" => "whalenic"}, fn ->
      moderator = moderator_fixture(%{role: "admin"})
      board = board_fixture(%{uri: "tea#{System.unique_integer([:positive])}", title: "Tea"})
      grant_board_access_fixture(moderator, board)

      {:ok, _thread, _meta} =
        Eirinchan.Posts.create_post(
          board,
          %{"body" => "green leaf", "subject" => "teaware", "post" => "New Topic"},
          config: Eirinchan.Runtime.Config.compose(nil, %{}, board.config_overrides),
          request: %{
            referer: "http://example.test/#{board.uri}/index.html",
            remote_ip: {198, 51, 100, 7}
          }
        )

      recent_page =
        conn
        |> login_moderator(moderator)
        |> get("/manage/recent-posts/browser")
        |> html_response(200)

      assert recent_page =~ ~s(class="post-wrapper")
      refute recent_page =~ "198.51.100.7"
      assert recent_page =~ "c2_"

      history_page =
        conn
        |> recycle()
        |> login_moderator(moderator)
        |> get("/manage/boards/#{board.uri}/ip/198.51.100.7/browser")
        |> html_response(200)

      cloaked = Eirinchan.IpCrypt.cloak_ip("198.51.100.7")

      assert history_page =~ "IP History: c2_"
      refute history_page =~ "IP History: 198.51.100.7"
      assert history_page =~ "/manage/boards/#{board.uri}/ip/#{cloaked}/browser/posts"
      refute history_page =~ "/manage/boards/#{board.uri}/ip/198.51.100.7/browser/posts"
    end)
  end

  test "immune viewers see raw ips when ipcrypt_immune_ip matches", %{conn: conn} do
    with_instance_config(
      %{"ipcrypt_key" => "whalenic", "ipcrypt_immune_ip" => "198.51.100.0/24"},
      fn ->
        moderator = moderator_fixture(%{role: "admin"})
        board = board_fixture(%{uri: "ip#{System.unique_integer([:positive])}", title: "IP Test"})

        {:ok, _thread, _meta} =
          Eirinchan.Posts.create_post(
            board,
            %{"body" => "green leaf", "subject" => "teaware", "post" => "New Topic"},
            config: Eirinchan.Runtime.Config.compose(nil, %{}, board.config_overrides),
            request: %{
              referer: "http://example.test/#{board.uri}/index.html",
              remote_ip: {203, 0, 113, 9}
            }
          )

        page =
          conn
          |> Map.put(:remote_ip, {198, 51, 100, 44})
          |> login_moderator(moderator)
          |> get("/manage/boards/#{board.uri}/ip/203.0.113.9/browser")
          |> html_response(200)

        assert page =~ "IP History: 203.0.113.9"
      end
    )
  end

  test "browser moderation pages can move threads and replies", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    source_board = board_fixture(%{uri: "src"})
    target_board = board_fixture(%{uri: "dst"})
    source_thread = thread_fixture(source_board, %{body: "Thread to move"})
    _reply = reply_fixture(source_board, source_thread, %{body: "Thread reply"})
    reply_source_thread = thread_fixture(source_board, %{body: "Reply source"})
    target_thread = thread_fixture(target_board, %{body: "Reply target"})
    movable_reply = reply_fixture(source_board, reply_source_thread, %{body: "Reply to move"})

    move_thread_page =
      conn
      |> login_moderator(moderator)
      |> get(
        "/manage/boards/#{source_board.uri}/threads/#{PublicIds.public_id(source_thread)}/move/browser"
      )
      |> html_response(200)

    assert move_thread_page =~ ~s(class="mod-action-shell")
    assert move_thread_page =~ ~s(class="mod-action-form")
    assert move_thread_page =~ ~s(id="target_board_uri")
    refute move_thread_page =~ ~s(class="mod-form-table")

    move_thread_conn =
      conn
      |> login_moderator(moderator)
      |> patch(
        "/manage/boards/#{source_board.uri}/threads/#{PublicIds.public_id(source_thread)}/browser/move",
        %{
          "target_board_uri" => target_board.uri
        }
      )

    {:ok, moved_thread} = Eirinchan.Posts.get_post_by_internal_id(target_board, source_thread.id)

    assert redirected_to(move_thread_conn) ==
             "/#{target_board.uri}/res/#{PublicIds.public_id(moved_thread)}.html"

    assert {:error, :not_found} =
             Eirinchan.Posts.get_thread(source_board, PublicIds.public_id(source_thread))

    assert {:ok, [_moved_thread, _moved_reply]} =
             Eirinchan.Posts.get_thread(target_board, PublicIds.public_id(moved_thread))

    move_reply_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/boards/#{source_board.uri}/posts/#{movable_reply.id}/browser/move", %{
        "target_board_uri" => target_board.uri,
        "target_thread_id" => Integer.to_string(PublicIds.public_id(target_thread))
      })

    assert redirected_to(move_reply_conn) ==
             "/#{target_board.uri}/res/#{PublicIds.public_id(target_thread)}.html"

    assert {:ok, [_thread]} =
             Eirinchan.Posts.get_thread(source_board, PublicIds.public_id(reply_source_thread))

    assert {:ok, [_target, moved_reply]} =
             Eirinchan.Posts.get_thread(target_board, PublicIds.public_id(target_thread))

    assert moved_reply.id == movable_reply.id
  end

  test "browser moderator messages page sends and replies to PMs", %{conn: conn} do
    sender = moderator_fixture(%{role: "admin"})
    recipient = moderator_fixture(%{role: "mod"})

    send_conn =
      conn
      |> login_moderator(sender)
      |> post("/manage/messages/browser", %{
        "recipient_id" => Integer.to_string(recipient.id),
        "subject" => "Heads up",
        "body" => "Check reports"
      })

    assert redirected_to(send_conn) == "/manage/messages/browser"

    inbox_page =
      conn
      |> recycle()
      |> login_moderator(recipient)
      |> get("/manage/messages/browser")
      |> html_response(200)

    assert inbox_page =~ "Moderator Messages"
    assert inbox_page =~ "Heads up"
    assert inbox_page =~ "Check reports"
    assert inbox_page =~ sender.username

    [message | _] = Eirinchan.Moderation.list_inbox(recipient)

    reply_conn =
      conn
      |> recycle()
      |> login_moderator(recipient)
      |> post("/manage/messages/browser", %{
        "recipient_id" => Integer.to_string(sender.id),
        "reply_to_id" => Integer.to_string(message.id),
        "body" => "Handled"
      })

    assert redirected_to(reply_conn) == "/manage/messages/browser"

    sender_page =
      conn
      |> recycle()
      |> login_moderator(sender)
      |> get("/manage/messages/browser")
      |> html_response(200)

    assert sender_page =~ "Handled"
    assert sender_page =~ recipient.username
  end

  test "dashboard messages fieldset shows noticeboard preview and links", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin", username: "admin"})

    {:ok, entry_one} =
      Noticeboard.create_entry(%{
        subject: "How 2 Janny",
        body_html: "1. Delete spam",
        author_name: "admin",
        mod_user_id: moderator.id,
        posted_at: ~N[2024-02-09 19:17:33]
      })

    {:ok, entry_two} =
      Noticeboard.create_entry(%{
        subject: "Advertising",
        body_html: "Only advertise to 4chan.",
        author_name: "admin",
        mod_user_id: moderator.id,
        posted_at: ~N[2024-02-09 19:17:41]
      })

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage")
      |> html_response(200)

    assert page =~ "Messages"
    assert page =~ "Noticeboard:"
    assert page =~ ~s(href="/manage/noticeboard##{entry_two.id}")
    assert page =~ "Advertising"
    assert page =~ ~s(href="/manage/noticeboard##{entry_one.id}")
    assert page =~ "How 2 Janny"
    assert page =~ ~s(href="/manage/noticeboard")
    assert page =~ "View all noticeboard entries"
    assert page =~ ~s(href="/manage/announcement/browser")
    assert page =~ "PM inbox (0 unread)"
  end

  test "noticeboard page renders old-vichan style entries and admin can delete them", %{
    conn: conn
  } do
    moderator = moderator_fixture(%{role: "admin", username: "admin"})

    {:ok, entry} =
      Noticeboard.create_entry(%{
        subject: "Advertising",
        body_html: "Only advertise to 4chan.<br>Not elsewhere.",
        author_name: "admin",
        mod_user_id: moderator.id,
        posted_at: ~N[2024-02-09 19:17:41]
      })

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/noticeboard")
      |> html_response(200)

    assert page =~ "<h1>Noticeboard</h1>"
    assert page =~ "Post to noticeboard"
    assert page =~ "Advertising"
    assert page =~ "Only advertise to 4chan."
    assert page =~ ~s(id="#{entry.id}")
    assert page =~ "[delete]"

    token = EirinchanWeb.ManagePageHTML.noticeboard_delete_token(entry)

    conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> delete("/manage/noticeboard/delete/#{entry.id}/#{token}")

    assert redirected_to(conn) == "/manage/noticeboard"
    assert is_nil(Noticeboard.get_entry(entry.id))
  end

  test "mods can post noticeboard entries and janitors cannot", %{conn: conn} do
    mod = moderator_fixture(%{role: "mod", username: "moduser"})
    janitor = moderator_fixture(%{role: "janitor", username: "janitor"})

    conn =
      conn
      |> login_moderator(mod)
      |> post("/manage/noticeboard", %{
        "subject" => "Heads up",
        "body" => "Check reports"
      })

    assert redirected_to(conn) =~ "/manage/noticeboard#"

    assert [%Noticeboard.Entry{subject: "Heads up", author_name: "moduser"} | _] =
             Noticeboard.list_entries()

    denied =
      conn
      |> recycle()
      |> login_moderator(janitor)
      |> post("/manage/noticeboard", %{
        "subject" => "Nope",
        "body" => "Should fail"
      })

    assert html_response(denied, 403) =~ "Moderator access required."
  end

  test "browser edits never expose a tripcode secret in the name field", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture()
    thread = thread_fixture(board)
    reply = reply_fixture(board, thread)
    id = PublicIds.public_id(reply)
    path = "/manage/boards/#{board.uri}/posts/#{id}/edit/browser"
    conn = login_moderator(conn, moderator)

    assert redirected_to(patch(conn, path, %{"name" => "Alice##example", "body" => "Edited"}))
    assert {:ok, updated} = Eirinchan.Posts.get_post(board, id)
    assert updated.name == "Alice"
    assert String.starts_with?(updated.tripcode, "!!")

    page = get(conn, path) |> html_response(200)
    assert page =~ updated.tripcode
    assert Floki.attribute(Floki.parse_document!(page), "input[name=name]", "value") == ["Alice"]
    refute page =~ "##example"
  end

  test "browser edit post page matches vichan form structure and updates posts", %{conn: conn} do
    moderator = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{uri: "editx", title: "EditX"})

    thread =
      thread_fixture(board, %{name: "Anon", email: "sage", subject: "Old", body: "Old body"})

    page =
      conn
      |> login_moderator(moderator)
      |> get("/manage/boards/#{board.uri}/posts/#{PublicIds.public_id(thread)}/edit/browser")
      |> html_response(200)

    assert page =~ "<h1>Edit post</h1>"
    assert page =~ ~s(name="name")
    assert page =~ ~s(name="email")
    assert page =~ ~s(name="subject")
    assert page =~ ~s(name="body")
    assert page =~ ~s(value="Update")
    refute page =~ "Back to Manage"

    update_conn =
      conn
      |> recycle()
      |> login_moderator(moderator)
      |> patch("/manage/boards/#{board.uri}/posts/#{PublicIds.public_id(thread)}/edit/browser", %{
        "name" => "Changed",
        "email" => "noko",
        "subject" => "New",
        "body" => "New body"
      })

    assert redirected_to(update_conn) =~ "/#{board.uri}/res/#{PublicIds.public_id(thread)}"
    assert {:ok, updated} = Eirinchan.Posts.get_post(board, PublicIds.public_id(thread))
    assert updated.name == "Changed"
    assert updated.email == "noko"
    assert updated.subject == "New"
    assert updated.body == "New body"
  end

  defp normalized_text(node) do
    node
    |> Floki.text(sep: " ")
    |> String.replace(~r/\s+/, " ")
    |> String.trim()
  end
end
