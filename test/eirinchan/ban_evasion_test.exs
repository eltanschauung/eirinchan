defmodule Eirinchan.BanEvasionTest do
  use Eirinchan.DataCase, async: true
  alias Eirinchan.{BanCookie, Bans, BrowserIdentity}
  alias Eirinchan.Posts.{RequestGuards, UploadCheck}

  setup do
    board = board_fixture()

    request = %{
      browser_ref: BrowserIdentity.reference("fixture"),
      remote_ip: {198, 51, 100, 7},
      user_agent: "curl/8.0"
    }

    {:ok, source} =
      Bans.create_ban(%{
        cookie_ref: BanCookie.target(request),
        board_id: board.id,
        ip_subnet: "192.0.2.0/24",
        expires_at: DateTime.add(DateTime.utc_now(), 600)
      })

    %{board: board, request: request, source: source}
  end

  test "upload and submission share permanent scoped targets without duplicates", %{
    board: board,
    request: r,
    source: source
  } do
    config = Eirinchan.Runtime.Config.compose(nil, %{}, %{ipaccess: false})
    assert {:error, :banned} = UploadCheck.check(board, %{"image_count" => "1"}, r, config)
    assert {:error, :banned} = RequestGuards.validate_ban(%{}, r, board, config)
    assert length(Bans.list_bans()) == 3

    assert %{reason: "VPN", expires_at: nil, user_agent: nil} =
             Bans.active_ban_for_request(board, r.remote_ip)

    refute Bans.active_ban_for_request(board, {198, 51, 100, 8})
    refute Bans.active_ban_for_request(board_fixture(), r.remote_ip, user_agent: r.user_agent)

    assert %{reason: "Ban Evasion", expires_at: nil, ip_subnet: nil} =
             Bans.active_ban_for_request(board, nil, user_agent: r.user_agent)

    assert Bans.get_ban(source.id).expires_at == source.expires_at

    assert {:error, :banned} =
             RequestGuards.validate_ban(
               %{},
               %{remote_ip: {198, 51, 100, 9}, user_agent: r.user_agent},
               board,
               config
             )

    assert length(Bans.list_bans()) == 3
  end

  test "normal browsers get only an exact IPv6 ban on a new network", %{board: board, request: r} do
    r = %{r | remote_ip: "2001:db8::12", user_agent: "Mozilla/5.0 Firefox/123"}
    assert {:error, :banned} = RequestGuards.validate_ban(%{}, r, board, %{})
    assert %{reason: "VPN", expires_at: nil} = Bans.active_ban_for_request(board, r.remote_ip)
    refute Bans.active_ban_for_request(board, "2001:db8::13", user_agent: r.user_agent)
  end

  test "IP-only, original network and proxy matches do not escalate", %{board: board, request: r} do
    for req <- [
          %{r | remote_ip: "192.0.2.1"},
          %{remote_ip: "192.0.2.1", user_agent: r.user_agent},
          %{remote_ip: r.remote_ip, forwarded_for: "192.0.2.1"},
          %{r | remote_ip: "127.0.0.1"}
        ] do
      assert {:error, :banned} = RequestGuards.validate_ban(%{}, req, board, %{proxy_check: true})
    end

    assert length(Bans.list_bans()) == 1
  end

  test "explicit agent bound to another address enforces a new global IP ban", %{board: board} do
    {:ok, _} = Bans.create_ban(%{ip_subnet: "203.0.113.2", user_agent: "Synthetic/1"})
    req = %{remote_ip: "198.51.100.10", user_agent: "Synthetic/1"}
    assert {:error, :banned} = RequestGuards.validate_ban(%{}, req, board, %{})

    assert %{reason: "VPN", board_id: nil} =
             Bans.active_ban_for_request(board_fixture(), req.remote_ip)
  end

  test "recognizes specific client tokens only" do
    for ua <- [
          "curl/8.1",
          "Facebook",
          "facebookexternalhit/1.1",
          "Mozilla/5.0 [FBAN/FB4A;FBAV/1]",
          "http.rb/ (Mastodon/5)"
        ] do
      assert Bans.Evasion.unusual_agent?(ua)
    end

    for ua <- [
          nil,
          "",
          "Mozilla/5.0 (curl/8)",
          "curling/3",
          "curl/8\ninvalid",
          String.duplicate("a", 1025)
        ] do
      refute Bans.Evasion.unusual_agent?(ua)
    end
  end
end
