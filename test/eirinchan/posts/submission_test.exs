defmodule Eirinchan.Posts.SubmissionTest do
  use Eirinchan.DataCase, async: false

  alias Eirinchan.Boards.BoardRecord
  alias Eirinchan.Posts
  alias Eirinchan.Posts.{Post, PublicIds, Submission, Text}
  alias Eirinchan.Runtime.Config

  defmodule Preparer do
    def prepare_uploads(attrs, _config, _opts) do
      send(self(), :prepared)
      if hook = Process.delete(__MODULE__), do: hook.()
      {:ok, Map.put(attrs, "__upload_entries__", [])}
    end

    def cleanup_uploads(%{"__upload_entries__" => []}), do: send(self(), :cleaned)
  end

  setup do
    board = board_fixture()

    config =
      Config.compose(nil, %{}, %{generation_strategy: "build_on_load"},
        request_host: "example.test"
      )

    request = %{referer: "http://example.test/#{board.uri}/index.html"}
    opts = [config: config, request: request, upload_preparer: Preparer]
    %{board: board, opts: opts, attrs: %{"post" => "New Topic", "body" => "Synthetic thread"}}
  end

  test "first rejection stops admission before preparation", %{board: board, opts: opts} do
    assert {:error, :thread_not_found} =
             Posts.create_public_post(
               board,
               %{"thread" => "999999", "post" => "Reply", "body" => ""},
               opts
             )

    refute_received :prepared
    refute_received :cleaned
  end

  test "cleanup also runs if publication raises after commit", %{
    board: board,
    opts: opts,
    attrs: attrs
  } do
    assert_raise RuntimeError, "synthetic failure", fn ->
      Submission.create(board, attrs, opts[:config], opts, fn _, _, _, _ ->
        raise "synthetic failure"
      end)
    end

    assert_received :prepared
    assert_received :cleaned
    refute_received :cleaned
    assert Repo.get_by(Post, board_id: board.id, body: attrs["body"])
  end

  for {reason, change} <- [
        thread_locked: [locked: true],
        reply_hard_limit: [cached_reply_count: 1]
      ] do
    test "rechecks #{reason} under lock after preparation", %{
      board: board,
      opts: opts,
      attrs: attrs
    } do
      assert {:ok, thread, _} =
               Posts.create_post(board, attrs, Keyword.delete(opts, :upload_preparer))

      before = Repo.get!(BoardRecord, board.id).next_public_post_id

      Process.put(Preparer, fn ->
        Repo.update_all(from(p in Post, where: p.id == ^thread.id), set: unquote(change))
      end)

      reply = %{
        "thread" => to_string(PublicIds.public_id(thread)),
        "post" => "Reply",
        "body" => "late reply"
      }

      opts = put_in(opts, [:config, :reply_hard_limit], 1)
      assert {:error, unquote(reason)} = Posts.create_public_post(board, reply, opts)
      assert_received :prepared
      assert_received :cleaned
      refute_received :cleaned
      refute Repo.exists?(from p in Post, where: p.thread_id == ^thread.id)
      assert Repo.get!(BoardRecord, board.id).next_public_post_id == before
    end
  end

  test "timings sum sub-millisecond guards before rounding and omit unattempted persistence" do
    metrics =
      Submission.Timing.metrics(%{
        request_guards: 400,
        thread_lock: 400,
        validation_base: 1200,
        thread_lookup: 2000,
        upload_prepare: 3000
      })

    assert metrics.request_guards_ms == 1
    assert metrics.validation_ms == 4
    assert metrics.upload_prepare_ms == 3
    assert metrics.persistence_ms == nil
  end

  test "legacy wordfilter forms run in order before markup escaping" do
    config =
      Config.compose()
      |> Map.put(:wordfilters, [
        {"a.b", "first"},
        ["FIRST", "second"],
        %{"pattern" => "^sec", "replacement" => "th", "regex" => "on"},
        %{pattern: "thond", replacement: "<tinyboard"}
      ])

    assert %{"body" => "&lt;tinyboard axb"} = Text.normalize(%{"body" => "A.B axb"}, config)
  end
end
