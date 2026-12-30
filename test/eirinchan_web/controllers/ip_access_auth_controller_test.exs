defmodule EirinchanWeb.IpAccessAuthControllerTest do
  use EirinchanWeb.ConnCase, async: false
  import ExUnit.CaptureLog

  alias Eirinchan.EventLog
  alias Eirinchan.IpAccessEntry
  alias Eirinchan.Settings

  setup do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-ipauth-controller-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)
    Eirinchan.Repo.delete_all(IpAccessEntry)
    :ets.delete_all_objects(:eirinchan_ip_access_auth_throttle)

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
      :ets.delete_all_objects(:eirinchan_ip_access_auth_throttle)
    end)

    %{settings_path: path}
  end

  test "default auth page renders without the site layout", %{conn: conn} do
    html = get(conn, "/auth") |> html_response(200)

    assert html =~ "IP Access Auth"
    assert html =~ "/stylesheets/style.css"
    refute html =~ "/auth/yotsuba.css"

    assert [_] =
             Floki.find(
               Floki.parse_document!(html),
               "form[autocomplete=off] input[type=password][autocomplete=off]"
             )

    assert html =~ "Enter a password to gain access."
    refute html =~ "Theme"
    refute html =~ "Signed in as"
    assert html =~ ~s(href="mailto:example@example.com")
  end

  test "auth respects saved and automatic themes on first paint and failed HTML submissions", %{
    conn: conn
  } do
    board_fixture(%{
      uri: "b",
      config_overrides: %{default_theme: "yotsuba", default_theme_dark: "tomorrow"}
    })

    auto = conn |> get("/auth") |> html_response(200) |> Floki.parse_document!()

    assert Floki.attribute(auto, "link[data-auto-theme-alternate]", "media") == [
             "(prefers-color-scheme: dark)"
           ]

    assert Floki.attribute(auto, "style#loading-background", "media") == [
             "(prefers-color-scheme: dark)"
           ]

    for {key, value} <- [
          {"theme", "tomorrow"},
          {"board_themes", Jason.encode!(%{"b" => "tomorrow"}) |> URI.encode_www_form()}
        ] do
      themed = put_req_cookie(conn, key, value)

      for html <- [
            html_response(get(themed, "/auth"), 200),
            html_response(post(themed, "/auth", %{"access_code" => "bad"}), 422)
          ] do
        doc = Floki.parse_document!(html)

        assert ["/stylesheets/tomorrow.css" <> _] =
                 Floki.attribute(doc, "link#stylesheet", "href")

        assert ["all"] = Floki.attribute(doc, "style#loading-background", "media")
        assert ["tomorrow.css"] = Floki.attribute(doc, "body", "data-stylesheet")
      end
    end
  end

  test "inline submissions share the normal credential checks and cookie", %{conn: conn} do
    configured_password("door")
    inline = put_req_header(conn, "x-eirinchan-auth", "inline")
    failed = post(inline, "/auth", %{"password" => "wrong"})
    assert json_response(failed, 422) == %{"error" => "Invalid password."}
    refute failed.resp_cookies["eirinchan_access"]
    result = post(inline, "/auth", %{"password" => "door", "return_to" => "//outside.example"})
    assert json_response(result, 200) == %{"redirect" => "/"}
    assert result.resp_cookies["eirinchan_access"].http_only
    assert [cache] = get_resp_header(result, "cache-control")
    assert cache =~ "no-store"
  end

  test "auth contact email comes from instance config", %{conn: conn} do
    {:ok, _config} =
      Settings.update_instance_config_from_json(
        Jason.encode!(%{contact_email: "contact@instance.test"})
      )

    html = get(conn, "/auth") |> html_response(200)

    assert html =~ ~s(href="mailto:contact@instance.test")
    refute html =~ ~s(href="mailto:example@example.com")
  end

  test "custom auth path rewrites to the auth controller and posts update the configured access entries",
       %{
         conn: conn
       } do
    {:ok, _config} =
      Settings.update_instance_config_from_json(
        Jason.encode!(%{
          ip_access_passwords: ["letmein", "other"],
          ip_access_auth: %{
            auth_path: "/door",
            message: "Knock first.",
            title: "Secret Door"
          }
        })
      )

    page = get(conn, "/door") |> html_response(200)
    assert page =~ "Knock first."
    assert page =~ "<title>Secret Door</title>"

    post_conn =
      conn
      |> recycle()
      |> post("/door", %{"password" => "LETMEIN"})

    body = html_response(post_conn, 200)
    assert body =~ "Access granted."
    assert body =~ ~s(data-redirect-url="/")
    assert body =~ ~s(src="/js/auth-redirect.js)
    refute body =~ "setTimeout(function"

    assert [] == Eirinchan.Repo.all(IpAccessEntry)
    assert [session] = Eirinchan.Repo.all(Eirinchan.AccessSession)
    assert session.password == "LETMEIN"
    assert session.ip == "127.0.0.1"
    assert DateTime.diff(session.expires_at, session.authenticated_at) == 31_536_000
    cookie = post_conn.resp_cookies["eirinchan_access"]
    assert cookie.max_age == 31_536_000
    assert cookie.http_only and cookie.same_site == "Lax"
    refute cookie.value =~ "LETMEIN"
    refute body =~ "LETMEIN"
  end

  test "a cookie follows the browser and never grants another client on its subnet", %{conn: conn} do
    board = board_fixture(%{config_overrides: %{ipaccess: true, ipaccess_replies: false}})
    auth = post(conn, "/auth", %{"password" => configured_password("door")})

    submit = fn client ->
      client
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "test grant",
        "json_response" => "1",
        "post" => "New Topic"
      })
    end

    assert %{"error_code" => "ipaccess"} = json_response(submit.(conn), 403)
    moved = auth |> recycle() |> Map.put(:remote_ip, {192, 0, 2, 22})
    assert %{"id" => _} = json_response(submit.(moved), 200)
    assert [%{post_count: 1}] = Eirinchan.Repo.all(Eirinchan.AccessSession)
    assert [%{auth_password: "door"}] = Eirinchan.Repo.all(Eirinchan.PostAuthContext)
  end

  test "gateway, feedback and preflight use the same cookie, including upload waits", %{
    conn: conn
  } do
    board = board_fixture(%{config_overrides: %{ipaccess: true, ipaccess_time: 2}})
    auth = post(conn, "/auth", %{"password" => configured_password("door")})
    token = auth.resp_cookies["eirinchan_access"].value

    gateway = fn value ->
      Plug.Test.conn(:get, "/__goaway/api/ipaccess")
      |> Map.put(:host, "localhost")
      |> Plug.Test.put_req_cookie("eirinchan_access", value)
      |> EirinchanWeb.Plugs.GoAwayApi.call([])
    end

    assert gateway.(token).status == 204
    assert gateway.(String.duplicate("x", 43)).status == 403

    feedback =
      auth
      |> recycle()
      |> post("/feedback", %{"body" => "Cookie feedback works", "json_response" => "1"})

    assert json_response(feedback, 200) == %{"status" => "ok"}
    assert [_] = Eirinchan.Feedback.list_feedback()

    check = fn ->
      csrf = auth |> recycle() |> get("/csrf-token")

      csrf
      |> recycle()
      |> put_req_header("x-csrf-token", json_response(csrf, 200)["csrf_token"])
      |> post("/api/post/check", %{"board" => board.uri, "image_count" => "1"})
    end

    assert %{"error_code" => "ipaccess_time"} = json_response(check.(), 403)
    old = DateTime.add(DateTime.utc_now(), -24, :hour)
    Eirinchan.Repo.update_all(Eirinchan.AccessSession, set: [authenticated_at: old])
    Eirinchan.AccessList.cleanup()
    assert check.().status == 200
  end

  test "query parameters cannot supply passwords and failed passwords are not reflected", %{
    conn: conn
  } do
    configured_password("door")
    assert html_response(post(conn, "/auth?password=door", %{}), 422) =~ "Password is required."

    refute html_response(post(conn, "/auth", %{"password" => "secret-input"}), 422) =~
             "secret-input"
  end

  test "a banned access cookie follows network changes, shows the appeal page and cannot renew",
       %{conn: conn} do
    board = board_fixture()
    auth = post(conn, "/auth", %{"password" => configured_password("door")})
    token = auth.resp_cookies["eirinchan_access"].value

    moved =
      conn
      |> Map.put(:remote_ip, {192, 0, 2, 15})
      |> Plug.Test.put_req_cookie("eirinchan_access", token)

    post_conn =
      moved |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")

    assert %{"id" => id} =
             post(post_conn, "/#{board.uri}/post", %{
               "body" => "first",
               "post" => "New Topic",
               "json_response" => "1",
               "cookie_ref" => "forged"
             })
             |> json_response(200)

    {:ok, original} = Eirinchan.Posts.get_post(board, id)
    assert byte_size(original.cookie_ref) == 43
    refute original.cookie_ref == token

    assert {:ok, ban} =
             Eirinchan.Bans.create_ban(%{cookie_ref: original.cookie_ref, reason: "Cookie test"})

    blocked = post(moved, "/auth", %{"password" => "door"})
    html = html_response(blocked, 403)
    assert html =~ "You are banned."
    assert html =~ "Cookie test"
    refute html =~ original.cookie_ref
    refute blocked.resp_cookies["eirinchan_access"]
    assert Eirinchan.AccessSession.resolve(token)

    assert %{"error_code" => "banned"} =
             post(post_conn, "/#{board.uri}/post", %{
               "body" => "second",
               "post" => "New Topic",
               "json_response" => "1"
             })
             |> json_response(403)

    assert {:ok, _} = Eirinchan.Bans.update_ban(ban, %{active: false})

    # The blocked post also created an independent address ban.
    assert [%{reason: "VPN"} = address_ban] =
             Eirinchan.Bans.list_matching_bans(moved.remote_ip, include_inactive: false)

    assert post(moved, "/auth", %{"password" => "door"}).status == 403
    assert {:ok, _} = Eirinchan.Bans.update_ban(address_ban, %{active: false})
    assert html_response(post(moved, "/auth", %{"password" => "door"}), 200) =~ "Access granted."
  end

  test "a board ban leaves other boards accessible and a global ban blocks even a bad password",
       %{conn: conn} do
    board = board_fixture()
    board_fixture()
    ip = "192.0.2.9"
    conn = %{conn | remote_ip: {192, 0, 2, 9}}
    {:ok, _} = Eirinchan.Bans.create_ban(%{board_id: board.id, ip_subnet: ip})

    assert html_response(post(conn, "/auth", %{"password" => configured_password("door")}), 200) =~
             "Access granted."

    {:ok, _} = Eirinchan.Bans.create_ban(%{ip_subnet: ip})
    assert html_response(post(conn, "/auth", %{"password" => "wrong"}), 403) =~ "You are banned."

    blocked =
      conn
      |> put_req_header("x-eirinchan-auth", "inline")
      |> post("/auth", %{"password" => "door"})

    assert json_response(blocked, 403) == %{"banned" => true}
    refute blocked.resp_cookies["eirinchan_access"]
    assert html_response(get(conn, "/auth?banned=1"), 403) =~ "You are banned."
  end

  test "invalid passwords return validation feedback", %{conn: conn} do
    {conn, log} = with_log(fn -> post(conn, "/auth", %{"password" => "wrong"}) end)
    assert html_response(conn, 422) =~ "Invalid password."
    assert log =~ ~s|"event":"auth.ip_access.rejected"|
    assert log =~ ~s|"outcome":"invalid_password"|
    assert log =~ ~s|"status":"failed"|
    refute log =~ "submitted_value"
    refute log =~ "wrong"
    refute log =~ "127.0.0.0/24"
    assert log =~ conn.assigns.browser_ref
  end

  test "successful attempts log hashed correlation without credentials or raw subnet", %{
    conn: conn
  } do
    logger_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: logger_level) end)
    configured_password("door")
    conn = %{conn | remote_ip: {192, 0, 2, 10}}

    {conn, log} = with_log([level: :info], fn -> post(conn, "/auth", %{"password" => "DOOR"}) end)

    assert html_response(conn, 200) =~ "Access granted."
    assert log =~ ~s|"event":"auth.ip_access.granted"|
    assert log =~ ~s|"outcome":"granted"|
    assert log =~ ~s|"status":"passed"|
    refute log =~ "submitted_value"
    refute log =~ "DOOR"
    refute log =~ "192.0.2."
    refute log =~ "ip_subnet"
    assert log =~ EventLog.subject_id("192.0.2.0/24", :ip_access_audit_subnet)
    assert log =~ conn.assigns.browser_ref
  end

  test "missing password parameters are audited as failed submissions", %{conn: conn} do
    {conn, log} = with_log(fn -> post(conn, "/auth", %{}) end)

    assert html_response(conn, 422) =~ "Password is required."
    assert log =~ ~s|"outcome":"password_required"|
    assert log =~ ~s|"status":"failed"|
    refute log =~ "submitted_value"
  end

  test "invalid authentication attempts are throttled per subnet", %{conn: conn} do
    {:ok, _config} =
      Settings.update_instance_config_from_json(
        Jason.encode!(%{
          ip_access_passwords: ["door"],
          ip_access_auth: %{max_attempts: 2, global_max_attempts: 100, lockout_seconds: 60}
        })
      )

    first = post(conn, "/auth", %{"password" => "wrong"})
    assert html_response(first, 422) =~ "Invalid password."

    {limited, log} =
      with_log(fn -> conn |> recycle() |> post("/auth", %{"password" => "still-wrong"}) end)

    assert html_response(limited, 429) =~ "Too many attempts."
    assert get_resp_header(limited, "retry-after") == ["60"]
    assert log =~ ~s|"outcome":"rate_limited"|
    assert log =~ ~s|"status":"failed"|
    refute log =~ "submitted_value"
    refute log =~ "still-wrong"
    refute log =~ "127.0.0.0/24"
  end

  test "auth rejects while its subnet attempt is in flight and accepts after release", %{
    conn: conn
  } do
    {:ok, _} =
      Settings.update_instance_config_from_json(
        Jason.encode!(%{
          ip_access_passwords: ["door"],
          ip_access_auth: %{max_attempts: 1, global_max_attempts: 100, lockout_seconds: 60}
        })
      )

    {:ok, lease} =
      Eirinchan.IpAccessAuthThrottle.acquire(conn.remote_ip, %{
        max_attempts: 1,
        global_max_attempts: 100
      })

    try do
      denied = post(conn, "/auth", %{"password" => "door"})
      assert html_response(denied, 429) =~ "Too many attempts."
      assert get_resp_header(denied, "retry-after") == ["1"]
    after
      Eirinchan.IpAccessAuthThrottle.release(lease)
    end

    assert html_response(post(conn, "/auth", %{"password" => "door"}), 200) =~ "Access granted."
  end

  test "successful authentication normalizes same-origin referrers to local paths", %{conn: conn} do
    conn =
      conn
      |> put_req_header("referer", "http://www.example.com/bant/res/123?mode=compact#456")
      |> post("/auth", %{"password" => configured_password("door")})

    body = html_response(conn, 200)
    assert body =~ ~s(data-redirect-url="/bant/res/123?mode=compact#456")
    assert body =~ ~s(href="/bant/res/123?mode=compact#456")
  end

  test "successful authentication rejects unsafe referrers", %{conn: conn} do
    for referer <- [
          "https://attacker.example/phish",
          "http://www.example.com//attacker.example/phish",
          "/board/%2e%2e//attacker.example/phish",
          "//attacker.example/phish",
          "/\\attacker.example/phish",
          "http://user@www.example.com/phish"
        ] do
      response =
        conn
        |> recycle()
        |> put_req_header("referer", referer)
        |> post("/auth", %{"password" => configured_password("door")})
        |> html_response(200)

      assert response =~ ~s(data-redirect-url="/")
      refute response =~ "attacker.example"
    end
  end

  defp configured_password(password) do
    {:ok, _config} =
      Settings.update_instance_config_from_json(Jason.encode!(%{ip_access_passwords: [password]}))

    password
  end
end
