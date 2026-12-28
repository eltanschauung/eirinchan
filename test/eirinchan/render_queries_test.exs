defmodule Eirinchan.RenderQueriesTest do
  use Eirinchan.DataCase, async: false
  alias Eirinchan.Runtime.Config
  alias Eirinchan.Posts

  def inc(_, _, _, {caller, ref}) do
    if self() == caller, do: Process.put(ref, Process.get(ref, 0) + 1)
  end

  defp count(fun) do
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:eirinchan, :repo, :query], &__MODULE__.inc/4, {self(), ref})
    fun.()
    :telemetry.detach(ref)
    Process.get(ref, 0)
  end

  test "repeated cross-board references use one batch" do
    b = board_fixture(%{config_overrides: %{generation_strategy: "defer"}})
    c = Config.compose(nil, %{}, b.config_overrides, request_host: "example.test")
    t = thread_fixture(b)
    r = reply_fixture(b, t)
    other = board_fixture(%{config_overrides: %{generation_strategy: "defer"}})
    op = thread_fixture(other)

    Enum.each([1, 5, 10], fn n ->
      body = Enum.join(List.duplicate(">>>/#{b.uri}/#{r.public_id}", n), "\n")
      q = count(fn -> EirinchanWeb.PostView.body_segments(%{op | body: body}, other, op, c) end)
      assert q in 1..3
    end)
  end

  test "a page resolves cross-board replies once and keeps the correct parent paths" do
    b = board_fixture(%{config_overrides: %{generation_strategy: "defer"}})
    other = board_fixture(%{config_overrides: %{generation_strategy: "defer"}})
    c = Config.compose(nil, %{}, b.config_overrides)
    t = thread_fixture(b)
    parent = thread_fixture(other, %{subject: "Referenced topic"})
    reply = reply_fixture(other, parent)
    posts = List.duplicate(%{t | body: ">>>/#{other.uri}/#{reply.public_id} >>>/#{b.uri}/#{t.public_id}"}, 20)
    path = Eirinchan.ThreadPaths.thread_path(other, parent, c) <> "##{reply.public_id}"

    assert count(fn ->
             {_, {_, links}} = batch = EirinchanWeb.PostView.quote_links(posts, b, c)
             assert links[{other.uri, to_string(reply.public_id)}] == path
             assert map_size(links) == 2

             for post <- posts do
               EirinchanWeb.PostView.body_segments(post, b, t, c, quote_links: batch)
             end
           end) == 1
  end

  test "board reads batch missing previews and reuse warm entries" do
    b = board_fixture(%{config_overrides: %{generation_strategy: "defer"}})
    c = Config.compose(nil, %{}, b.config_overrides)
    Enum.each(1..10, fn n ->
      p = thread_fixture(b, %{body: "Thread number #{n}", subject: "Topic #{n}"})
      reply_fixture(b, p, %{body: "Reply #{n}"})
    end)

    Enum.each([1, 5, 10], fn n ->
      EirinchanWeb.FragmentCache.clear()

      f = fn ->
        {:ok, page} =
          Posts.list_threads_page(b, 1, config: %{c | threads_per_page: n, threads_preview: 2})

        assert length(page.threads) == n
      end

      assert count(f) <= 5
      assert count(f) <= 3
    end)
  end
end
