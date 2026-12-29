defmodule EirinchanWeb.UploadedFileControllerTest do
  use EirinchanWeb.ConnCase, async: true

  test "thumbnail route sends immutable cache headers for existing thumbs", %{conn: conn} do
    board = board_fixture()
    upload = upload_fixture("thumb-cache.png", "thumb-cache")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)
    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)

    conn =
      conn
      |> recycle()
      |> get(thread.thumb_path)

    assert response(conn, 200) != ""
    assert get_resp_header(conn, "cache-control") == ["public, max-age=31536000, immutable"]
    refute Map.has_key?(conn.assigns, :browser_ref)
    refute Map.has_key?(conn.assigns, :theme_name)
  end

  test "source route sends one-month cache headers for existing uploads", %{conn: conn} do
    board = board_fixture()
    upload = upload_fixture("src-cache.png", "src-cache")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)
    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)

    conn =
      conn
      |> recycle()
      |> get(thread.file_path)

    assert response(conn, 200) != ""
    assert get_resp_header(conn, "cache-control") == ["public, max-age=2592000"]
  end

  test "source route serves byte ranges for existing uploads", %{conn: conn} do
    board = board_fixture()
    upload = upload_fixture("range-cache.png", "range-cache")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)
    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)
    path = Eirinchan.Uploads.filesystem_path(thread.file_path)
    size = File.stat!(path).size

    conn =
      conn
      |> recycle()
      |> put_req_header("range", "bytes=0-31")
      |> get(thread.file_path)

    assert response(conn, 206) != ""
    assert [policy] = get_resp_header(conn, "content-security-policy")
    assert policy =~ "sandbox;"
    assert policy =~ "default-src 'none'"
    assert get_resp_header(conn, "accept-ranges") == ["bytes"]
    assert get_resp_header(conn, "content-range") == ["bytes 0-31/#{size}"]
  end

  test "source route rejects invalid byte ranges", %{conn: conn} do
    board = board_fixture()
    upload = upload_fixture("invalid-range.png", "invalid-range")

    create_conn =
      conn
      |> put_req_header("referer", "http://www.example.com/#{board.uri}/index.html")
      |> post(~p"/#{board.uri}/post", %{
        "body" => "first post",
        "file" => upload,
        "json_response" => "1",
        "post" => "New Topic"
      })

    assert %{"id" => id} = json_response(create_conn, 200)
    {:ok, [thread | _]} = Eirinchan.Posts.get_thread(board, id)

    path = Eirinchan.Uploads.filesystem_path(thread.file_path)
    size = File.stat!(path).size

    conn =
      conn
      |> recycle()
      |> put_req_header("range", "bytes=#{size}-#{size + 100}")
      |> get(thread.file_path)

    assert response(conn, 416) == ""
    assert get_resp_header(conn, "content-range") == ["bytes */#{size}"]
  end

  test "source route forces legacy active documents to download", %{conn: conn} do
    board = board_fixture()
    filename = "legacy-active.svg"
    path = Eirinchan.Uploads.filesystem_path("/#{board.uri}/src/#{filename}")

    File.mkdir_p!(Path.dirname(path))
    File.write!(path, ~s|<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>|)
    on_exit(fn -> File.rm(path) end)

    conn = get(conn, "/#{board.uri}/src/#{filename}")

    assert response(conn, 200) =~ "<script>"
    assert get_resp_header(conn, "content-type") == ["application/octet-stream; charset=utf-8"]

    assert get_resp_header(conn, "content-disposition") == [
             "attachment; filename*=UTF-8''legacy-active.svg"
           ]
  end

  test "only image types are inline in the thumbnail directory", %{conn: conn} do
    board = board_fixture()
    file = "/#{board.uri}/thumb/legacy.html"
    path = Eirinchan.Uploads.filesystem_path(file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "test")
    on_exit(fn -> File.rm(path) end)
    delivered = get(conn, file)
    assert response(delivered, 200) == "test"
    assert ["attachment;" <> _] = get_resp_header(delivered, "content-disposition")
    assert ["nosniff"] = get_resp_header(delivered, "x-content-type-options")
  end

  test "media delivery skips symlinks and directories", %{conn: conn} do
    board = board_fixture()
    file = "/#{board.uri}/src/link.png"
    path = Eirinchan.Uploads.filesystem_path(file)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path <> ".fixture", "test")
    File.ln_s!(path <> ".fixture", path)

    on_exit(fn ->
      File.rm(path)
      File.rm(path <> ".fixture")
    end)

    assert conn |> get(file) |> response(404)
    File.rm!(path)
    File.mkdir!(path)
    on_exit(fn -> File.rmdir(path) end)
    assert conn |> get(file) |> response(404)
  end

  test "uploaded file route returns not found for missing files", %{conn: conn} do
    board = board_fixture()

    conn = get(conn, "/#{board.uri}/src/missing.png")

    assert response(conn, 404) == "File not found"
  end

  test "thumbnail route returns not found for missing files", %{conn: conn} do
    board = board_fixture()

    conn = get(conn, "/#{board.uri}/thumb/missing.png")

    assert response(conn, 404) == "File not found"
  end
end
