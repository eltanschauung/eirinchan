defmodule Eirinchan.Posts.Reply do
  @moduledoc false
  import Ecto.Query, only: [from: 2]
  alias Eirinchan.Posts.{Email, Post}

  def apply_effects(nil, _attrs, _config, _repo, _now), do: []

  def apply_effects(thread, attrs, config, repo, now) do
    maybe_bump_thread(thread, attrs, config, repo, now)
    maybe_cycle_thread(thread, config, repo)
  end

  defp maybe_bump_thread(%{sage: true}, _, _, _, _), do: :ok

  defp maybe_bump_thread(thread, _attrs, %{anti_bump_flood: true}, repo, now) do
    bump_at =
      from(post in Post,
        where:
          post.id == ^thread.id or
            (post.thread_id == ^thread.id and
               fragment(
                 "COALESCE(lower(trim(?)), '') NOT IN ('sage', 'polite sage')",
                 post.email
               )),
        select: max(post.inserted_at)
      )
      |> repo.one()

    repo.update_all(
      from(post in Post, where: post.id == ^thread.id),
      set: [bump_at: bump_at || thread.inserted_at || now]
    )
  end

  defp maybe_bump_thread(thread, attrs, config, repo, now) do
    if not Email.sage?(attrs["email"]) and bump_allowed?(thread, config, repo) do
      repo.update_all(from(post in Post, where: post.id == ^thread.id), set: [bump_at: now])
    end
  end

  defp bump_allowed?(thread, config, repo) do
    if config.reply_limit in [0, nil] do
      true
    else
      replies =
        repo.aggregate(from(post in Post, where: post.thread_id == ^thread.id), :count, :id)

      replies + 1 < config.reply_limit
    end
  end

  defp maybe_cycle_thread(thread, config, repo) do
    if thread.cycle and config.cycle_limit not in [0, nil] do
      replies =
        repo.all(
          from(post in Post,
            where: post.thread_id == ^thread.id,
            order_by: [desc: post.inserted_at, desc: post.id],
            offset: ^config.cycle_limit,
            select: post.id
          )
        )

      jobs = Eirinchan.Posts.MediaCleanup.schedule(replies, repo)

      if replies != [] do
        repo.delete_all(from(post in Post, where: post.id in ^replies))
      end

      jobs
    else
      []
    end
  end
end
