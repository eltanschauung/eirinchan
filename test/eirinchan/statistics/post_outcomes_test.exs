defmodule Eirinchan.Statistics.PostOutcomesTest do
  use ExUnit.Case, async: true
  alias Eirinchan.Statistics.{PostOutcomes, RequestClassifier}

  test "only bounded server outcomes become counters" do
    conn = Plug.Test.conn(:post, "/api/post") |> Plug.Conn.put_status(422)
    assert PostOutcomes.metrics(conn) == []

    metrics =
      conn |> PostOutcomes.mark(:post, :body_required, false) |> RequestClassifier.metrics()

    assert "posting.post.body_required.422.text" in metrics

    assert ["posting.check.other.422.attachment"] =
             conn |> PostOutcomes.mark(:check, "private input", true) |> PostOutcomes.metrics()
  end

  test "daily totals combine hours and keep blocked uploads out of submission rates" do
    report =
      PostOutcomes.summarize([
        {~U[2026-01-01 11:00:00Z], %{"posting.post.accepted.200.text" => 3}},
        {~U[2026-01-01 12:00:00Z], %{"posting.post.upload_failed.500.attachment" => 1}},
        {~U[2026-01-02 00:00:00Z], %{"posting.check.ipaccess.403.attachment" => 2}},
        {~U[2026-01-02 01:00:00Z], nil}
      ])

    assert %{accepted: 3, rejected: 1, blocked: 2, rate: "25.0%"} = report.total
    assert [{~D[2026-01-02], %{rate: "—"}}, {~D[2026-01-01], %{rate: "25.0%"}}] = report.days
  end
end
