defmodule Eirinchan.Posts.MediaCleanup do
  @moduledoc false
  import Ecto.Query
  require Logger
  alias Eirinchan.Posts.{Post, PostFile}

  def delete(post, repo) do
    repo.transaction(fn ->
      current =
        repo.one(
          from(p in Post,
            where: p.id == ^post.id and p.board_id == ^post.board_id,
            lock: "FOR UPDATE"
          )
        )

      if !current or current.thread_id != post.thread_id or current.ip_subnet != post.ip_subnet,
        do: repo.rollback(:stale_media)

      ids =
        if current.thread_id,
          do: [current.id],
          else:
            repo.all(
              from(p in Post,
                where: p.id == ^current.id or p.thread_id == ^current.id,
                select: p.id
              )
            )

      jobs = schedule(ids, repo)
      repo.delete!(current)
      jobs
    end)
  end

  def schedule([], _repo), do: []

  def schedule(ids, repo) do
    primary = repo.all(from(p in Post, where: p.id in ^ids, select: {p.file_path, p.thumb_path}))

    extra =
      repo.all(from(f in PostFile, where: f.post_id in ^ids, select: {f.file_path, f.thumb_path}))

    schedule_paths(Enum.flat_map(primary ++ extra, &Tuple.to_list/1), repo)
  end

  def schedule_paths(paths, repo) do
    paths = paths |> Enum.filter(&valid_path?/1) |> Enum.uniq()

    if paths == [] do
      []
    else
      {_, jobs} =
        repo.insert_all("pending_media_deletions", Enum.map(paths, &%{path: &1}),
          returning: [:id, :path]
        )

      jobs
    end
  end

  defp valid_path?("/" <> rest),
    do: not Enum.any?(String.split(rest, "/"), &(&1 in ["", ".", ".."]))

  defp valid_path?(_), do: false

  def retry(repo) do
    repo.all(
      from(j in "pending_media_deletions",
        order_by: j.id,
        limit: 500,
        select: %{id: j.id, path: j.path}
      )
    )
    |> remove(repo)
  end

  def remove([], _repo), do: :ok

  def remove(jobs, repo) do
    paths = Enum.map(jobs, & &1.path)

    retained =
      for schema <- [Post, PostFile],
          {src, thumb} <-
            repo.all(
              from(p in schema,
                where: p.file_path in ^paths or p.thumb_path in ^paths,
                select: {p.file_path, p.thumb_path}
              )
            ),
          path <- [src, thumb],
          into: MapSet.new(),
          do: path

    done = for job <- jobs, MapSet.member?(retained, job.path) or unlink(job.path), do: job.id
    repo.delete_all(from(j in "pending_media_deletions", where: j.id in ^done))
    if length(done) != length(jobs), do: Logger.warning("Media cleanup pending retry")
    :ok
  rescue
    _ -> Logger.warning("Media cleanup deferred")
  end

  defp unlink(path),
    do:
      valid_path?(path) and
        File.rm(Eirinchan.Uploads.filesystem_path(path)) in [:ok, {:error, :enoent}]
end
