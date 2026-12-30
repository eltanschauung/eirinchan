defmodule EirinchanWeb.ManageSessionControllerTest do
  use EirinchanWeb.ConnCase, async: false
  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  setup do
    :ets.delete_all_objects(:eirinchan_manage_login_throttle)
    on_exit(fn -> :ets.delete_all_objects(:eirinchan_manage_login_throttle) end)
    :ok
  end

  test "login creates a moderator session and logout clears it", %{conn: conn} do
    moderator = moderator_fixture(%{username: "admin", password: "correct horse battery staple"})

    login_conn =
      conn
      |> put_req_header("accept", "application/json")
      |> post("/manage/login", %{
        "username" => moderator.username,
        "password" => "correct horse battery staple"
      })

    assert %{
             "data" => %{
               "id" => id,
               "username" => "admin",
               "role" => "admin"
             }
           } = json_response(login_conn, 200)

    session_conn =
      login_conn
      |> recycle()
      |> put_req_header("accept", "application/json")
      |> get("/manage/session")

    assert %{"data" => %{"id" => ^id, "username" => "admin", "role" => "admin"}} =
             json_response(session_conn, 200)

    logout_conn =
      login_conn
      |> recycle()
      |> put_req_header("accept", "application/json")
      |> delete("/manage/logout")

    assert %{"status" => "ok"} = json_response(logout_conn, 200)

    unauthorized_conn =
      logout_conn
      |> recycle()
      |> put_req_header("accept", "application/json")
      |> get("/manage/session")

    assert %{"error" => "unauthorized"} = json_response(unauthorized_conn, 401)
  end

  test "a session requires its own login proof even with IP locking disabled", %{conn: conn} do
    with_instance_config(%{mod_lock_ip: false}, fn ->
      user = moderator_fixture(%{password: "test-only password"})

      login =
        post(conn, "/manage/login", %{"username" => user.username, "password" => "test-only password"})

      assert %{
               value: proof,
               http_only: true,
               same_site: "Lax",
               path: "/"
             } = login.resp_cookies["eirinchan_mod_proof"]

      refute login.resp_body =~ proof
      refute proof in Map.values(get_session(login))

      session = recycle(login)
      moved = %{session | remote_ip: {192, 0, 2, 33}}
      assert get(moved, "/manage/session").status == 200

      without = Plug.Test.delete_req_cookie(session, "eirinchan_mod_proof")
      assert get(without, "/manage/session").status == 401
      assert get(without, "/manage/config/browser").status == 302

      other = put_req_cookie(without, "eirinchan_mod_proof", EirinchanWeb.ManageSecurity.generate_token())
      assert get(other, "/manage/dashboard").status == 401

      logout = delete(session, "/manage/logout")
      assert logout.resp_cookies["eirinchan_mod_proof"].max_age == 0
      assert get(session, "/manage/session").status == 401
    end)
  end

  test "saved custom code stays out of moderator board pages", %{conn: conn} do
    with_instance_config(%{allow_user_custom_code: true}, fn ->
      board = board_fixture()
      url = "/#{board.uri}/index.html"
      visitor = get(conn, url) |> html_response(200)
      staff = login_moderator(conn, moderator_fixture()) |> get(url) |> html_response(200)

      for script <- ["options/user-js.js", "options/user-css.js"] do
        assert visitor =~ script
        refute staff =~ script
      end

      assert staff
             |> Floki.parse_document!()
             |> Floki.attribute("meta[name='eirinchan:allow-user-custom-code']", "content") == ["false"]
    end)
  end

  test "both logout routes invalidate the server session, including a previously issued cookie",
       %{conn: conn} do
    for route <- ["/manage/logout", "/manage/logout/browser"] do
      moderator = moderator_fixture()
      original = login_moderator(conn, moderator)
      logout = delete(original, route)
      assert logout.status in [200, 302]

      denied = original |> put_req_header("accept", "application/json") |> get("/manage/session")
      assert json_response(denied, 401)["error"] == "unauthorized"
    end
  end

  test "logout cannot revoke a newer session and stale account edits fail", %{conn: conn} do
    user = moderator_fixture(%{password: "test-only password"})
    assert {:ok, current} = Eirinchan.Moderation.authenticate(user.username, "test-only password")
    :ok = Eirinchan.Moderation.revoke_session(user)

    assert {:error, %Ecto.Changeset{}} =
             Eirinchan.Moderation.update_user(user, %{role: "janitor"})

    assert conn |> login_moderator(current) |> get("/manage/session") |> json_response(200)
  end

  test "malformed login fields and non-body credentials cannot start a session", %{conn: conn} do
    for params <- [
          %{},
          %{"username" => %{}, "password" => "test"},
          %{"username" => "example", "password" => []}
        ] do
      denied =
        conn |> put_req_header("accept", "application/json") |> post("/manage/login", params)

      assert json_response(denied, 401)["error"] == "invalid_credentials"
      refute get_session(denied, :moderator_user_id)
    end

    assert {"", ""} ==
             EirinchanWeb.ManageSecurity.credentials(%{
               body_params: %{},
               query_params: %{"username" => "example", "password" => "example"}
             })
  end

  test "invalid time ordering and a missing action secret fail closed", %{conn: conn} do
    user = moderator_fixture()
    authenticated = login_moderator(conn, user)

    for invalid <- [
          delete_session(authenticated, :secure_manage_token),
          put_session(
            authenticated,
            :moderator_session_last_seen_at,
            System.system_time(:second) + 500
          )
        ] do
      assert invalid |> get("/manage/session") |> json_response(401)
    end
  end

  test "login rejects while all configured attempts are in flight", %{conn: conn} do
    moderator = moderator_fixture(%{username: "admin", password: "correct horse battery staple"})
    config = %{mod_login_max_attempts: 5}

    leases =
      for _ <- 1..1 do
        {:ok, lease} =
          Eirinchan.ManageLoginThrottle.acquire(moderator.username, conn.remote_ip, config)

        lease
      end

    try do
      denied =
        conn
        |> put_req_header("accept", "application/json")
        |> post("/manage/login", %{
          "username" => moderator.username,
          "password" => "correct horse battery staple"
        })

      assert %{"error" => "rate_limited"} = json_response(denied, 429)
      assert get_resp_header(denied, "retry-after") == ["1"]
    after
      Enum.each(leases, &Eirinchan.ManageLoginThrottle.release/1)
    end
  end

  test "sessions are invalidated after password hash changes", %{conn: conn} do
    moderator = moderator_fixture(%{username: "admin", password: "correct horse battery staple"})

    login_conn =
      conn
      |> put_req_header("accept", "application/json")
      |> post("/manage/login", %{
        "username" => moderator.username,
        "password" => "correct horse battery staple"
      })

    updated =
      moderator
      |> Eirinchan.Moderation.ModUser.create_changeset(%{
        "username" => moderator.username,
        "password" => "new correct horse battery staple",
        "role" => moderator.role
      })
      |> Ecto.Changeset.apply_changes()

    Eirinchan.Repo.update_all(
      from(user in Eirinchan.Moderation.ModUser, where: user.id == ^moderator.id),
      set: [
        password_hash: updated.password_hash,
        password_salt: updated.password_salt,
        updated_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
      ]
    )

    assert %{"error" => "unauthorized"} =
             login_conn
             |> recycle()
             |> put_req_header("accept", "application/json")
             |> get("/manage/session")
             |> json_response(401)
  end

  test "sessions are invalidated when the client IP changes", %{conn: conn} do
    moderator = moderator_fixture(%{username: "admin", password: "correct horse battery staple"})

    login_conn =
      conn
      |> put_req_header("accept", "application/json")
      |> post("/manage/login", %{
        "username" => moderator.username,
        "password" => "correct horse battery staple"
      })

    assert %{"error" => "unauthorized"} =
             login_conn
             |> recycle()
             |> Map.put(:remote_ip, {8, 8, 8, 8})
             |> put_req_header("accept", "application/json")
             |> get("/manage/session")
             |> json_response(401)
  end

  test "older sessions are invalidated after a new login for the same moderator", %{conn: conn} do
    moderator = moderator_fixture(%{username: "admin", password: "correct horse battery staple"})

    first_login =
      conn
      |> put_req_header("accept", "application/json")
      |> post("/manage/login", %{
        "username" => moderator.username,
        "password" => "correct horse battery staple"
      })

    _second_login =
      conn
      |> recycle()
      |> put_req_header("accept", "application/json")
      |> post("/manage/login", %{
        "username" => moderator.username,
        "password" => "correct horse battery staple"
      })

    assert %{"error" => "unauthorized"} =
             first_login
             |> recycle()
             |> put_req_header("accept", "application/json")
             |> get("/manage/session")
             |> json_response(401)
  end

  test "sessions expire after configured idle timeout", %{conn: conn} do
    moderator = moderator_fixture(%{username: "admin", password: "correct horse battery staple"})

    login_conn =
      conn
      |> put_req_header("accept", "application/json")
      |> post("/manage/login", %{
        "username" => moderator.username,
        "password" => "correct horse battery staple"
      })

    stale_conn =
      login_conn
      |> recycle()
      |> Phoenix.ConnTest.init_test_session(%{
        moderator_user_id: get_session(login_conn, :moderator_user_id),
        moderator_proof_digest: get_session(login_conn, :moderator_proof_digest),
        secure_manage_token: get_session(login_conn, :secure_manage_token),
        moderator_session_fingerprint: get_session(login_conn, :moderator_session_fingerprint),
        moderator_login_ip: get_session(login_conn, :moderator_login_ip),
        moderator_session_issued_at: get_session(login_conn, :moderator_session_issued_at),
        moderator_session_last_seen_at: System.system_time(:second) - 3 * 60 * 60
      })
      |> put_req_header("accept", "application/json")

    assert %{"error" => "unauthorized"} =
             stale_conn
             |> get("/manage/session")
             |> json_response(401)
  end

  test "sessions expire after configured absolute lifetime", %{conn: conn} do
    moderator = moderator_fixture(%{username: "admin", password: "correct horse battery staple"})

    login_conn =
      conn
      |> put_req_header("accept", "application/json")
      |> post("/manage/login", %{
        "username" => moderator.username,
        "password" => "correct horse battery staple"
      })

    stale_conn =
      login_conn
      |> recycle()
      |> Phoenix.ConnTest.init_test_session(%{
        moderator_user_id: get_session(login_conn, :moderator_user_id),
        moderator_proof_digest: get_session(login_conn, :moderator_proof_digest),
        secure_manage_token: get_session(login_conn, :secure_manage_token),
        moderator_session_fingerprint: get_session(login_conn, :moderator_session_fingerprint),
        moderator_login_ip: get_session(login_conn, :moderator_login_ip),
        moderator_session_issued_at: System.system_time(:second) - 24 * 60 * 60,
        moderator_session_last_seen_at: System.system_time(:second)
      })
      |> put_req_header("accept", "application/json")

    assert %{"error" => "unauthorized"} =
             stale_conn
             |> get("/manage/session")
             |> json_response(401)
  end

  test "manage routes reject anonymous requests", %{conn: conn} do
    conn =
      conn
      |> put_req_header("accept", "application/json")
      |> get("/manage/boards")

    assert %{"error" => "unauthorized"} = json_response(conn, 401)
  end

  test "login rejects invalid credentials", %{conn: conn} do
    moderator_fixture(%{username: "admin", password: "correct horse battery staple"})

    {conn, log} =
      with_log(fn ->
        conn
        |> put_req_header("accept", "application/json")
        |> post("/manage/login", %{"username" => "admin", "password" => "wrong"})
      end)

    assert %{"error" => "invalid_credentials"} = json_response(conn, 401)
    assert log =~ ~s|"event":"auth.manage.rejected"|
    assert log =~ ~s|"outcome":"invalid_credentials"|
    assert log =~ ~s|"username_id":|
    refute log =~ "wrong"
  end

  test "login is rate limited after repeated failures", %{conn: conn} do
    moderator_fixture(%{username: "admin", password: "correct horse battery staple"})

    failure =
      fn attempt_conn ->
        attempt_conn
        |> put_req_header("accept", "application/json")
        |> post("/manage/login", %{"username" => "admin", "password" => "wrong"})
      end

    conn = failure.(conn)
    assert %{"error" => "invalid_credentials"} = json_response(conn, 401)

    conn = failure.(recycle(conn))
    assert %{"error" => "invalid_credentials"} = json_response(conn, 401)

    conn = failure.(recycle(conn))
    assert %{"error" => "invalid_credentials"} = json_response(conn, 401)

    conn = failure.(recycle(conn))
    assert %{"error" => "invalid_credentials"} = json_response(conn, 401)

    conn = failure.(recycle(conn))
    assert %{"error" => "rate_limited"} = json_response(conn, 429)
    assert get_resp_header(conn, "retry-after") != []
  end

  test "login throttles username rotation from one IP", %{conn: conn} do
    last_conn =
      Enum.reduce(1..20, conn, fn attempt, attempt_conn ->
        response_conn =
          attempt_conn
          |> put_req_header("accept", "application/json")
          |> post("/manage/login", %{
            "username" => "rotated-#{attempt}",
            "password" => "wrong"
          })

        expected_status = if attempt == 20, do: 429, else: 401
        assert response(response_conn, expected_status)
        recycle(response_conn)
      end)

    blocked_conn =
      last_conn
      |> put_req_header("accept", "application/json")
      |> post("/manage/login", %{"username" => "another-name", "password" => "wrong"})

    assert %{"error" => "rate_limited"} = json_response(blocked_conn, 429)
  end

  test "role hierarchy gates read-only, moderator, and admin manage routes", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board)
    janitor = moderator_fixture(%{role: "janitor"})
    mod = moderator_fixture(%{role: "mod"})
    other_board = board_fixture()

    grant_board_access_fixture(janitor, board)
    grant_board_access_fixture(mod, board)

    janitor_conn =
      conn
      |> login_moderator(janitor)
      |> put_req_header("accept", "application/json")

    assert %{"data" => [%{"uri" => uri}]} =
             janitor_conn
             |> get("/manage/boards")
             |> json_response(200)

    assert uri == board.uri

    assert %{"error" => "forbidden"} =
             janitor_conn
             |> recycle()
             |> login_moderator(janitor)
             |> put_secure_manage_token()
             |> put_req_header("accept", "application/json")
             |> patch("/manage/boards/#{board.uri}/threads/#{thread.id}", %{"locked" => "true"})
             |> json_response(403)

    assert %{"error" => "forbidden"} =
             janitor_conn
             |> recycle()
             |> login_moderator(janitor)
             |> put_req_header("accept", "application/json")
             |> get("/manage/boards/#{other_board.uri}")
             |> json_response(403)

    assert %{"data" => %{"locked" => true}} =
             conn
             |> recycle()
             |> login_moderator(mod)
             |> put_secure_manage_token()
             |> put_req_header("accept", "application/json")
             |> patch("/manage/boards/#{board.uri}/threads/#{thread.id}", %{"locked" => "true"})
             |> json_response(200)

    assert %{"error" => "forbidden"} =
             conn
             |> recycle()
             |> login_moderator(mod)
             |> put_secure_manage_token()
             |> put_req_header("accept", "application/json")
             |> post("/manage/boards", %{uri: "staff", title: "Staff"})
             |> json_response(403)
  end

  test "mutating manage routes reject missing secure tokens", %{conn: conn} do
    board = board_fixture()
    thread = thread_fixture(board)
    moderator = moderator_fixture(%{role: "mod"}) |> grant_board_access_fixture(board)

    assert %{"error" => "invalid_secure_token"} =
             conn
             |> login_moderator(moderator)
             |> put_req_header("accept", "application/json")
             |> patch("/manage/boards/#{board.uri}/threads/#{thread.id}", %{"locked" => "true"})
             |> json_response(403)
  end
end
