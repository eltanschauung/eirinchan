defmodule Eirinchan.MediaCleanupTest do
  use Eirinchan.DataCase, async: false
  alias Eirinchan.{Posts, Runtime.Config, Uploads}

  test "cycling removes original and thumbnail after commit" do
    b = board_fixture(%{config_overrides: %{cycle_limit: 1, generation_strategy: "defer"}})
    c = Config.compose(nil, %{}, b.config_overrides, request_host: "example.test")
    t = thread_fixture(b)
    {:ok, t} = Posts.update_thread_state(b, t.id, %{"cycle" => "true"}, config: c)
    r = reply_fixture(b, t, %{file: upload_fixture("test.png")})
    files = Enum.map([r.file_path, r.thumb_path], &Uploads.filesystem_path/1)
    assert Enum.all?(files, &File.exists?/1)
    reply_fixture(b, t, %{body: "newer reply"})

    refute Repo.get(Posts.Post, r.id)
    refute Enum.any?(files, &File.exists?/1)
  end
end
