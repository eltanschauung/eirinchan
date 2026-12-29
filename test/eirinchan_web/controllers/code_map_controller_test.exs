defmodule EirinchanWeb.CodeMapControllerTest do
  use EirinchanWeb.ConnCase, async: true
  alias EirinchanWeb.CodeMap

  test "the direct URL rejects anonymous and expired sessions", %{conn: conn} do
    assert get(conn, "/codemap").status == 401

    expired =
      conn
      |> login_moderator(moderator_fixture(%{role: "mod"}))
      |> put_session(:moderator_session_issued_at, 1)
      |> put_session(:moderator_session_last_seen_at, 1)

    assert get(expired, "/codemap?flow=reports").status == 401
  end

  test "a janitor cannot access any reading path", %{conn: conn} do
    janitor = login_moderator(conn, moderator_fixture(%{role: "janitor"}))
    assert get(janitor, "/codemap?flow=staff").status == 403
  end

  for role <- ["mod", "admin"] do
    @role role
    test "#{role} can read the map without exposing it to caches", %{conn: conn} do
      response = conn |> login_moderator(moderator_fixture(%{role: @role})) |> get("/codemap")
      assert html_response(response, 200) =~ "Open a thread"
      assert hd(get_resp_header(response, "cache-control")) =~ "no-store"
      assert get_resp_header(response, "etag") == []
      assert hd(get_resp_header(response, "x-robots-tag")) =~ "noindex"
    end
  end

  test "each path renders its own question and navigable steps", %{conn: conn} do
    staff = login_moderator(conn, moderator_fixture(%{role: "mod"}))
    paths = CodeMap.paths()
    assert Enum.uniq_by(paths, & &1.id) == paths

    for path <- paths do
      doc =
        staff |> get("/codemap?flow=" <> path.id) |> html_response(200) |> Floki.parse_document!()

      assert Floki.text(Floki.find(doc, "h1")) == path.question

      assert Floki.attribute(doc, "nav a[aria-current=page]", "href") == [
               "/codemap?flow=" <> path.id
             ]

      assert length(Floki.find(doc, "article")) == length(path.steps)
      assert Floki.attribute(doc, "input[checked]", "id") == ["s1"]
    end

    assert html_response(get(staff, "/codemap?flow=unknown"), 200) =~ "System overview"
    overview = staff |> get("/codemap") |> html_response(200) |> Floki.parse_document!()

    for url <- Floki.attribute(overview, "main a[href^='/codemap']", "href") do
      params = URI.decode_query(URI.parse(url).query)
      assert Enum.any?(paths, &(&1.id == params["flow"]))
      assert params["step"] in [nil, "1", "2", "3", "4"]
    end

    doc =
      staff |> get("/codemap?flow=reply&step=3") |> html_response(200) |> Floki.parse_document!()

    assert Floki.attribute(doc, "input[checked]", "id") == ["s3"]
  end

  test "source anchors and suggested tests still exist" do
    for path <- CodeMap.paths() do
      assert File.regular?(path.test), path.test

      for step <- path.steps do
        assert File.read!(step.file) =~ step.anchor, "#{step.anchor} missing in #{step.file}"
      end
    end
  end
end
