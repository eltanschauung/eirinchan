defmodule Eirinchan.ApiParityTest do
  use EirinchanWeb.ConnCase, async: false
  alias Eirinchan.{Repo, Posts, Build}
  import Ecto.Query

  test "generated and dynamic api", %{conn: conn} do
    b =
      board_fixture(%{
        config_overrides: %{generation_strategy: "defer", poster_ids: true, api: %{enabled: true}}
      })

    c =
      Eirinchan.Runtime.Config.compose(nil, %{}, b.config_overrides, request_host: "example.test")

    t = thread_fixture(b)
    Repo.update_all(from(p in Posts.Post, where: p.id == ^t.id), set: [poster_id: "ABCDE"])
    EirinchanWeb.FragmentCache.clear()
    :ok = Build.build_thread(b, t.id, config: c)

    file =
      File.read!(Path.join([Build.board_root(), b.uri, c.dir.res, "#{t.public_id}.json"]))
      |> Jason.decode!()

    web =
      conn
      |> put_req_header("accept", "application/json")
      |> get("/api/#{b.uri}/res/#{t.public_id}")
      |> json_response(200)

    assert hd(file["posts"])["id"] == "ABCDE"
    assert file == web
  end
end
