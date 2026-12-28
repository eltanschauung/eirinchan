defmodule Eirinchan.RenderQueriesTest do
  use Eirinchan.DataCase, async: false
  alias Eirinchan.Runtime.Config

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
end
