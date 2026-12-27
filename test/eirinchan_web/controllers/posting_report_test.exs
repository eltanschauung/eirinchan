defmodule EirinchanWeb.PostingReportTest do
  use EirinchanWeb.ConnCase, async: false
  alias Eirinchan.Statistics
  alias Eirinchan.Statistics.Store

  test "administrators can review the last month without seeing unrelated counters", %{conn: conn} do
    now = Statistics.hour_start_unix(DateTime.utc_now())

    assert {:ok, :ok} =
             Store.add_counters(now - 29 * 86400, %{
               "posting.post.accepted.200.text" => 3,
               "posting.post.invalid_image.422.attachment" => 1,
               "requests.other" => 2
             })

    assert {:ok, :ok} =
             Store.add_counters(now - 32 * 86400, %{"posting.post.stale.422.text" => 1})

    admin = moderator_fixture(%{role: "admin"})
    html = conn |> login_moderator(admin) |> get("/manage/posting") |> html_response(200)
    assert html =~ "invalid_image"
    assert html =~ "25.0%"
    refute html =~ "requests.other"
    refute html =~ "stale"
  end

  test "IPAuth entries are private to admins and show both sources safely", %{conn: conn} do
    assert {:ok, _} = Eirinchan.AccessList.record_access("192.0.2.0/24", "legacy-door")

    assert {:ok, token} =
             Eirinchan.IpAccessAuth.authorize({192, 0, 2, 9}, "<door>", %{passwords: ["<door>"]})

    assert redirected_to(get(conn, "/manage/ipauth")) == "/manage/login"
    moderator = moderator_fixture(%{role: "mod"})
    denied = conn |> login_moderator(moderator) |> get("/manage/ipauth") |> html_response(403)
    refute denied =~ "legacy-door"

    admin = moderator_fixture(%{role: "admin"})
    response = conn |> login_moderator(admin) |> get("/manage/ipauth")
    assert [cache] = get_resp_header(response, "cache-control")
    assert cache =~ "no-store"
    html = html_response(response, 200)
    assert html =~ "192.0.2.0/24"
    assert html =~ "legacy-door"
    assert html =~ "192.0.2.9"
    assert html =~ "&lt;door&gt;"
    refute html =~ token
    refute html =~ "<door>"
  end

  test "anonymous visitors cannot read the posting report", %{conn: conn} do
    assert redirected_to(get(conn, "/manage/posting")) == "/manage/login"
  end
end
