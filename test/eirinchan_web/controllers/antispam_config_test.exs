defmodule EirinchanWeb.AntispamConfigTest do
  use EirinchanWeb.ConnCase, async: false

  test "a Vichan message goes through the normal rejection response", %{conn: conn} do
    board =
      board_fixture(%{
        config_overrides: %{
          filters: [%{condition: %{body: "/hello/i"}, action: "reject", message: "Not allowed"}]
        }
      })

    response =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post("/#{board.uri}/post", %{
        "body" => "HELLO",
        "post" => "New Topic",
        "json_response" => "1"
      })

    assert %{"error_code" => "antispam", "error" => "Not allowed"} = json_response(response, 422)
  end

  test "the instance editor omits the policy and rejects non-admin access", %{conn: conn} do
    admin = moderator_fixture(%{role: "admin"})
    page = conn |> login_moderator(admin) |> get("/manage/config/browser") |> html_response(200)
    assert page =~ ~s(<label for="config_json">JSON</label>)
    refute page =~ ~s(id="antispam")
    refute page =~ "flood-match"
    mod = moderator_fixture(%{role: "mod"})

    denied =
      conn
      |> recycle()
      |> login_moderator(mod)
      |> get("/manage/config/browser")
      |> html_response(403)

    assert denied =~ "Administrator access required."
    refute denied =~ "flood-match"
  end

  test "native challenge verification uses the provider's check response", %{conn: conn} do
    server = serve_json_response("1")
    on_exit(server.stop)

    board =
      board_fixture(%{
        config_overrides: %{
          captcha: %{
            provider: "native",
            native: %{
              provider_check: server.url,
              provider_get: "/challenge",
              new_thread_capt: true
            }
          }
        }
      })

    form = conn |> get("/#{board.uri}/index.html") |> html_response(200)
    assert form =~ ~s(data-native-captcha="/challenge")
    assert form =~ ~s(name="captcha_cookie")
    cfg = Eirinchan.Runtime.Config.compose(nil, board.config_overrides)

    assert {:error, :invalid_captcha} ==
             Eirinchan.Captcha.verify(cfg, %{"captcha_text" => "ok"}, %{})

    assert :ok ==
             Eirinchan.Captcha.verify(
               cfg,
               %{"captcha_text" => "ok", "captcha_cookie" => "test"},
               %{}
             )
  end

  test "the board view resolves board overrides and invalid filters cannot be saved", %{
    conn: conn
  } do
    admin = moderator_fixture(%{role: "admin"})
    board = board_fixture(%{config_overrides: %{flood_time: 12345}})
    url = "/manage/boards/#{board.uri}/config/browser"
    conn = login_moderator(conn, admin)
    page = conn |> get(url) |> html_response(200) |> Floki.parse_document!()
    assert page |> Floki.find("#antispam") |> Floki.text() =~ "12345"
    invalid = ~S({"filters":[{"action":"reject","condition":{"unknown":"x"}}]})

    assert conn |> patch(url, %{"config_json" => invalid}) |> html_response(422) =~
             "invalid spam filter"

    assert conn
           |> patch("/manage/config/browser", %{"config_json" => invalid})
           |> html_response(422) =~ "Invalid spam rule"
  end
end
