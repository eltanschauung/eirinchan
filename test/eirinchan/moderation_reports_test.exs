defmodule Eirinchan.ModerationReportsTest do
  use Eirinchan.DataCase, async: false

  alias Eirinchan.{Bans, Posts, Reports}

  defp report(board, post) do
    {:ok, report} = Reports.create_report(board, %{post_id: post.public_id, reason: "Spam"})
    report
  end

  test "post bans dismiss duplicate reports on the selected post only" do
    board = board_fixture()
    thread = thread_fixture(board)
    reply = reply_fixture(board, thread)
    untouched = report(board, thread)
    first = report(board, reply)
    second = report(board, reply)
    attrs = %{ip_subnet: "192.0.2.17", reason: "Spam", active: true}
    assert {:error, _} = Bans.create_post_ban(reply, %{attrs | ip_subnet: "invalid"})
    assert {:ok, _} = Bans.create_ban(attrs)
    assert Reports.list_reports(board, count: true) == 3
    assert {:ok, _} = Bans.create_post_ban(reply, attrs)
    assert [remaining] = Reports.list_reports(board)
    assert remaining.id == untouched.id
    for r <- [first, second], do: assert(Reports.get_report(r.id).dismissed_at)
    report(board, reply)
    assert Reports.list_reports(board, count: true) == 2
  end

  test "B24 closes a report even without attachments" do
    board = board_fixture()
    post = thread_fixture(board)
    Repo.update!(Ecto.Changeset.change(post, ip_subnet: "192.0.2.24"))
    report(board, post)

    assert {:ok, _} =
             Posts.ban_subnet_and_delete_files(
               board,
               post.public_id,
               moderator_fixture(%{role: "admin"})
             )

    assert Reports.list_reports(board) == []
  end

  test "failed or public file removal leaves the report open" do
    board = board_fixture()
    post = thread_fixture(board, %{password: "fixture", file: upload_fixture("test.png")})
    report(board, post)
    assert {:error, _} = Posts.delete_post_file(board, post.public_id, 9)
    assert {:ok, _} = Posts.public_delete_post_files(board, post.public_id, "fixture")
    assert Reports.list_reports(board, count: true) == 1
  end

  for action <- [
        :delete_post_files,
        :delete_post_file,
        :spoilerize_post_files,
        :spoilerize_post_file
      ] do
    test "#{action} clears the report" do
      board = board_fixture()
      post = thread_fixture(board, %{file: upload_fixture("test.png")})
      report(board, post)
      args = if unquote(action) in [:delete_post_file, :spoilerize_post_file], do: [0], else: []
      assert {:ok, _} = apply(Posts, unquote(action), [board, post.public_id | args])
      assert Reports.list_reports(board) == []
    end
  end

  test "thread controls and edits only clear the targeted post" do
    board = board_fixture()
    thread = thread_fixture(board)
    reply = reply_fixture(board, thread)
    report(board, thread)
    report(board, reply)
    assert {:ok, _} = Posts.update_thread_state(board, thread.public_id, %{})
    assert Reports.list_reports(board, count: true) == 2
    assert {:ok, _} = Posts.update_thread_state(board, thread.public_id, %{"locked" => true})
    assert [%{post_id: id}] = Reports.list_reports(board)
    assert id == reply.id
    assert {:ok, _} = Posts.update_post(board, reply.public_id, %{"body" => "Edited"})
    assert Reports.list_reports(board) == []
  end

  test "a thread move preserves open reply reports on the new board until the reply is moderated" do
    source = board_fixture()
    target = board_fixture()
    thread = thread_fixture(source)
    reply = reply_fixture(source, thread)
    other = thread_fixture(source, %{body: "Another"})
    report(source, thread)
    report(source, reply)
    assert {:ok, _} = Posts.move_thread(source, thread.public_id, target)
    assert Reports.list_reports(source) == []
    assert [%{post: moved}] = Reports.list_reports(target)
    assert moved.id == reply.id
    assert {:ok, _} = Posts.move_reply(target, moved.public_id, source, other.public_id)
    assert Reports.list_reports(target) == []
  end
end
