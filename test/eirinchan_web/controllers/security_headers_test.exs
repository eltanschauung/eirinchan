defmodule EirinchanWeb.SecurityHeadersTest do
  use EirinchanWeb.ConnCase, async: false

  test "browser responses include hardened security headers", %{conn: conn} do
    conn = get(conn, "/search", %{"q" => ""})

    assert get_resp_header(conn, "x-frame-options") == ["SAMEORIGIN"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "referrer-policy") == ["strict-origin-when-cross-origin"]
    assert [csp] = get_resp_header(conn, "content-security-policy")
    assert csp =~ "object-src 'none'"
    assert csp =~ "script-src 'self' blob: 'wasm-unsafe-eval'"
    refute csp =~ "script-src 'self' 'unsafe-inline'"
    assert [permissions] = get_resp_header(conn, "permissions-policy")
    assert permissions =~ "camera=()"
    assert permissions =~ "microphone=()"
    assert permissions =~ "geolocation=()"
  end

  test "api responses include hardened security headers", %{conn: conn} do
    conn = get(conn, "/api/boards.json")

    assert get_resp_header(conn, "x-frame-options") == ["SAMEORIGIN"]
    assert get_resp_header(conn, "x-content-type-options") == ["nosniff"]
    assert get_resp_header(conn, "referrer-policy") == ["strict-origin-when-cross-origin"]
    assert [_csp] = get_resp_header(conn, "content-security-policy")
    assert [permissions] = get_resp_header(conn, "permissions-policy")
    assert permissions =~ "camera=()"
    assert permissions =~ "microphone=()"
    assert permissions =~ "geolocation=()"
  end

  test "privileged pages cannot be framed or stored in browser caches", %{conn: conn} do
    admin = login_moderator(conn, moderator_fixture())

    for path <- ["/manage", "/manage/session", "/codemap"] do
      page = get(admin, path)
      assert page.status == 200
      assert get_resp_header(page, "x-frame-options") == ["DENY"]
      assert [policy] = get_resp_header(page, "content-security-policy")
      assert policy =~ "frame-ancestors 'none'"
      assert get_resp_header(page, "cache-control") == ["no-store"]
    end

    board = board_fixture()
    page = get(admin, "/#{board.uri}/index.html")
    assert page.status == 200
    assert get_resp_header(page, "cache-control") == ["no-store"]
    assert get_resp_header(page, "etag") == []
  end

  test "browser context supplements existing session and CSRF checks", %{conn: conn} do
    admin = login_moderator(conn, moderator_fixture())

    for {key, value} <- [
          {"origin", "https://other.example.com"},
          {"origin", "null"},
          {"sec-fetch-site", "same-site"},
          {"sec-fetch-site", "cross-site"}
        ] do
      assert admin |> put_req_header(key, value) |> delete("/manage/logout") |> response(403)
    end

    assert admin
           |> put_req_header("origin", "http://www.example.com")
           |> put_req_header("sec-fetch-site", "same-origin")
           |> delete("/manage/logout")
           |> response(200)
  end
end
