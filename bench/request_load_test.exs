defmodule Eirinchan.RequestLoadTest do
  @moduledoc """
  Run with `bash ops/run-tests.sh bench/request_load_test.exs` for a local comparison.

  The warm workload includes personalized fragments and conditional requests.
  Reductions cover the calling process only. Concurrent clients share one SQL
  sandbox connection, so elapsed time is useful for comparing revisions on
  the same machine, not predicting production capacity.
  """
  use EirinchanWeb.ConnCase, async: false

  @moduletag timeout: 180_000
  @samples 25
  @clients 4
  @rounds 10

  test "ownership lookups and board and thread refreshes" do
    board = board_fixture()
    token = browser_token("load-test")
    thread = thread_fixture(board)

    replies =
      for n <- 1..100 do
        body = ">>#{thread.public_id}\n#{n} " <> String.duplicate("test ", 48)
        reply_fixture(board, thread, %{body: body})
      end

    for n <- 1..9 do
      other = thread_fixture(board, %{body: "another #{n}"})
      reply_fixture(board, other, %{body: "yeah #{n}"})
    end

    Eirinchan.PostOwnership.record(token, thread.id)
    ids = Enum.map([thread | replies], & &1.public_id)
    path = Eirinchan.ThreadPaths.thread_path(board, thread, Eirinchan.Runtime.Config.compose())

    markers = fn ->
      token
      |> browser()
      |> put_req_header("content-type", "application/json")
      |> post("/api/you-markers/#{board.uri}", %{post_ids: ids})
      |> json_response(200)
    end

    requests =
      [{"markers", markers}] ++
        refreshes("index", "/#{board.uri}", token) ++ refreshes("thread", path, token)

    for {name, request} <- requests do
      for _ <- 1..3, do: request.()
      {:reductions, start} = Process.info(self(), :reductions)
      times = for _ <- 1..@samples, do: elem(:timer.tc(request), 0)
      {:reductions, finish} = Process.info(self(), :reductions)
      median = Enum.at(Enum.sort(times), div(@samples, 2))
      IO.puts("#{name} median_us=#{median} reductions=#{div(finish - start, @samples)}")
    end

    {elapsed, _} =
      :timer.tc(fn ->
        1..@clients
        |> Task.async_stream(
          fn _ ->
            for _ <- 1..@rounds, {_, request} <- requests, reduce: :ok do
              :ok ->
                request.()
                :ok
            end
          end,
          max_concurrency: @clients,
          timeout: 60_000
        )
        |> Enum.each(fn result -> assert {:ok, _} = result end)
      end)

    count = @clients * @rounds * length(requests)
    IO.puts("clients=#{@clients} requests=#{count} elapsed_ms=#{div(elapsed, 1000)}")
  end

  defp browser(token), do: put_req_cookie(build_conn(), "browser_token", token)

  defp refreshes(name, path, token) do
    url = path <> "?fragment=1"
    [etag] = token |> browser() |> get(url) |> get_resp_header("etag")

    [
      {name <> "304",
       fn ->
         token |> browser() |> put_req_header("if-none-match", etag) |> get(url) |> response(304)
       end},
      {name <> "200", fn -> token |> browser() |> get(url) |> response(200) end}
    ]
  end
end
