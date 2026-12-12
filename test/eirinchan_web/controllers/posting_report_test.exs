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

  test "anonymous visitors cannot read the posting report", %{conn: conn} do
    assert redirected_to(get(conn, "/manage/posting")) == "/manage/login"
  end
end
