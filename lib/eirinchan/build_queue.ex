defmodule Eirinchan.BuildQueue do
  @moduledoc """
  Minimal queue for deferred board/thread rebuild jobs.
  """

  import Ecto.Query, only: [from: 2]

  alias Eirinchan.Locking
  alias Eirinchan.BuildQueue.Job
  alias Eirinchan.Boards.BoardRecord
  alias Eirinchan.Repo

  def enqueue_thread(%BoardRecord{} = board, thread_id, opts \\ []) do
    case driver(opts) do
      "fs" ->
        enqueue_pending(%{board_id: board.id, kind: "thread", thread_id: thread_id}, opts)

      "none" ->
        {:ok, %Job{board_id: board.id, kind: "thread", thread_id: thread_id, status: "pending"}}

      _ ->
        enqueue_pending(%{board_id: board.id, kind: "thread", thread_id: thread_id}, opts)
    end
  end

  def enqueue_indexes(%BoardRecord{} = board, opts \\ []) do
    case driver(opts) do
      "fs" ->
        enqueue_pending(%{board_id: board.id, kind: "indexes"}, opts)

      "none" ->
        {:ok, %Job{board_id: board.id, kind: "indexes", status: "pending"}}

      _ ->
        enqueue_pending(%{board_id: board.id, kind: "indexes"}, opts)
    end
  end

  @lease_seconds 900

  def list_pending(opts \\ []) do
    case driver(opts) do
      "fs" ->
        list_pending_fs(opts)

      "none" ->
        []

      _ ->
        repo = Keyword.get(opts, :repo, Repo)
        board_id = Keyword.get(opts, :board_id)
        now = DateTime.utc_now()

        cutoff = DateTime.add(now, -@lease_seconds)

        query =
          from(job in Job,
            where:
              (job.status == "pending" and (is_nil(job.available_at) or job.available_at <= ^now)) or
                (job.status == "running" and (is_nil(job.started_at) or job.started_at < ^cutoff)),
            order_by: [asc: job.inserted_at, asc: job.id]
          )

        query =
          case board_id do
            nil -> query
            _ -> from(job in query, where: job.board_id == ^board_id)
          end

        repo.all(query)
    end
  end

  def mark_done(%Job{} = job, opts \\ []) do
    case driver(opts) do
      "fs" ->
        with {:ok, path} <- validated_fs_job_path(job, queue_config(opts)),
             :ok <- File.rm(path) do
          {:ok,
           %{
             job
             | status: "done",
               finished_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
           }}
        end

      "none" ->
        {:ok,
         %{
           job
           | status: "done",
             finished_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
         }}

      _ ->
        repo = Keyword.get(opts, :repo, Repo)
        finish(repo, job, &Job.done_changeset/1)
    end
  end

  def mark_running(%Job{} = job, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    case driver(opts) do
      "none" ->
        {:ok, %{job | status: "running"}}

      "fs" ->
        with {:ok, path} <- validated_fs_job_path(job, queue_config(opts)),
             claimed = fresh_claim_path(Path.dirname(path)),
             :ok <- File.rename(path, claimed),
             :ok <- File.touch(claimed) do
          {:ok, %{job | status: "running", driver_meta: %{job.driver_meta | path: claimed}}}
        end

      _ ->
        now = DateTime.utc_now()

        # Only the owner of this exact expired lease may count the lost
        # attempt. A fresh claim can never be completed by an older worker.
        if job.status == "running" and
             (is_nil(job.started_at) or DateTime.diff(now, job.started_at) >= @lease_seconds) do
          mark_failed(job, :lease_expired, opts)
        end

        query =
          from(j in Job,
            where: j.id == ^job.id and j.status == "pending" and
              (is_nil(j.available_at) or j.available_at <= ^now),
            select: j
          )

        case repo.update_all(query,
               set: [status: "running", started_at: now, available_at: nil, last_error: nil]
             ) do
          {1, [claimed]} -> {:ok, claimed}
          _ -> {:error, :already_claimed}
        end
    end
  end

  def mark_failed(%Job{} = job, reason, opts \\ []) do
    queue_config = queue_config(opts)

    max_attempts =
      opts
      |> Keyword.get(:max_attempts, Map.get(queue_config, :max_attempts, 3))
      |> normalize_max_attempts()

    repo = Keyword.get(opts, :repo, Repo)

    case driver(opts) do
      "fs" ->
        persist_fs_failure(job, reason, max_attempts, queue_config, opts)

      "none" ->
        {:ok, failed_job(job, reason, max_attempts)}

      _ ->
        finish(repo, job, &Job.failed_changeset(&1, reason, max_attempts))
    end
  end

  # During a claim, available_at records a newer request. Finish under a
  # row lock so an enqueue racing this transition cannot be lost.
  defp finish(repo, job, changeset) do
    repo.transaction(fn ->
      current = repo.one(from(j in Job, where: j.id == ^job.id, lock: "FOR UPDATE"))

      cond do
        is_nil(current) or current.status != "running" or current.started_at != job.started_at ->
          repo.rollback(:stale_claim)

        current.available_at ->
          current
          |> Ecto.Changeset.change(status: "pending", started_at: nil, attempts: 0)
          |> repo.update!()

        true ->
          current |> changeset.() |> repo.update!()
      end
    end)
  end

  defp enqueue_pending(payload, opts) do
    if driver(opts) == "fs" do
      case Enum.find(list_pending_fs(opts), &matches_payload?(&1, payload)) do
        nil -> enqueue_fs(payload, opts)
        job -> {:ok, job}
      end
    else
      repo = Keyword.get(opts, :repo, Repo)
      now = DateTime.utc_now()

      %Job{}
      |> Job.changeset(payload)
      |> repo.insert(
        conflict_target:
          {:unsafe_fragment,
           "(board_id, kind, COALESCE(thread_id, -1)) WHERE status IN ('pending','running')"},
        on_conflict: [set: [available_at: now]],
        returning: true
      )
    end
  end

  defp matches_payload?(%Job{} = job, payload) do
    job.board_id == payload.board_id and
      job.kind == payload.kind and
      job.thread_id == Map.get(payload, :thread_id)
  end

  defp enqueue_fs(payload, opts) do
    queue_config = queue_config(opts)
    path = Path.join(queue_root(queue_config), queue_filename())
    directory = Path.dirname(path)
    _ = File.mkdir_p(directory)

    result =
      Locking.with_exclusive_lock(lock_config(opts), "build_queue", fn ->
        payload
        |> Map.put(:inserted_at, DateTime.utc_now() |> DateTime.truncate(:microsecond))
        |> then(&atomic_write_json(path, &1))
      end)

    case result do
      :ok ->
        {:ok,
         %Job{
           board_id: payload.board_id,
           kind: payload.kind,
           thread_id: payload[:thread_id],
           status: "pending",
           inserted_at: DateTime.utc_now() |> DateTime.truncate(:microsecond),
           driver_meta: %{path: path, driver: "fs"}
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp list_pending_fs(opts) do
    queue_config = queue_config(opts)
    board_id = Keyword.get(opts, :board_id)
    root = queue_root(queue_config)

    if File.dir?(root) do
      for path <- Path.wildcard(Path.join(root, "*.running")),
          {:ok, %{type: :regular, mtime: at}} <- [File.lstat(path, time: :posix)],
          at < System.system_time(:second) - @lease_seconds do
        recovery = fresh_claim_path(root)

        with %Job{} = job <- fs_job_from_path(path),
             true <- is_nil(board_id) or job.board_id == board_id,
             :ok <- File.rename(path, recovery),
             :ok <- File.touch(recovery) do
          recovered = %{job | driver_meta: %{job.driver_meta | path: recovery}}
          mark_failed(recovered, :lease_expired, opts)
        end
      end

      root
      |> Path.join("*.json")
      |> Path.wildcard()
      |> Enum.sort()
      |> Enum.map(&fs_job_from_path/1)
      |> Enum.reject(&is_nil/1)
      |> maybe_filter_board(board_id)
    else
      []
    end
  end

  defp fs_job_from_path(path) do
    with {:ok, body} <- File.read(path),
         {:ok, decoded} <- Jason.decode(body),
         board_id when is_integer(board_id) <- decoded["board_id"],
         kind when kind in ["thread", "indexes"] <- decoded["kind"],
         status when status in [nil, "pending"] <- decoded["status"] do
      inserted_at =
        case decoded["inserted_at"] do
          value when is_binary(value) ->
            case DateTime.from_iso8601(value) do
              {:ok, datetime, _offset} -> datetime
              _ -> DateTime.utc_now() |> DateTime.truncate(:microsecond)
            end

          _ ->
            DateTime.utc_now() |> DateTime.truncate(:microsecond)
        end

      %Job{
        board_id: board_id,
        kind: kind,
        thread_id: decoded["thread_id"],
        status: "pending",
        attempts: normalize_fs_attempts(decoded["attempts"]),
        last_error: normalize_fs_error(decoded["last_error"]),
        inserted_at: inserted_at,
        driver_meta: %{path: path, driver: "fs"}
      }
    else
      _ -> nil
    end
  end

  defp maybe_filter_board(jobs, nil), do: jobs
  defp maybe_filter_board(jobs, board_id), do: Enum.filter(jobs, &(&1.board_id == board_id))

  defp driver(opts) do
    opts
    |> queue_config()
    |> Map.get(:enabled, "db")
    |> case do
      true -> "fs"
      value when value in [nil, false, "none"] -> "none"
      value when is_binary(value) -> value
      _ -> "db"
    end
  end

  defp queue_config(opts) do
    opts
    |> Keyword.get(:config, %{})
    |> case do
      %{queue: queue} when is_map(queue) ->
        Map.merge(%{enabled: "db", path: "tmp/queue/build", max_attempts: 3}, queue)

      _ ->
        %{enabled: "db", path: "tmp/queue/build", max_attempts: 3}
    end
  end

  defp lock_config(opts) do
    opts
    |> Keyword.get(:config, %{})
    |> case do
      %{lock: lock} when is_map(lock) -> Map.merge(%{enabled: "none", path: "tmp/locks"}, lock)
      _ -> %{enabled: "none", path: "tmp/locks"}
    end
  end

  defp queue_root(queue_config) do
    queue_config
    |> Map.get(:path, "tmp/queue/build")
    |> Path.expand(project_root())
  end

  defp fresh_claim_path(root) do
    Path.join(root, Base.url_encode64(:crypto.strong_rand_bytes(18), padding: false) <> ".running")
  end

  defp queue_filename do
    timestamp =
      System.system_time(:microsecond)
      |> Integer.to_string()
      |> String.pad_leading(20, "0")

    "#{timestamp}-#{System.unique_integer([:positive])}.json"
  end

  defp persist_fs_failure(job, reason, max_attempts, queue_config, opts) do
    Locking.with_exclusive_lock(lock_config(opts), "build_queue", fn ->
      with {:ok, path} <- validated_fs_job_path(job, queue_config),
           {:ok, body} <- File.read(path),
           {:ok, payload} when is_map(payload) <- Jason.decode(body) do
        persisted_attempts = normalize_fs_attempts(payload["attempts"])
        attempts = max(persisted_attempts, normalize_fs_attempts(job.attempts)) + 1
        terminal? = attempts >= max_attempts
        now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
        error = format_failure(reason)

        updated_payload =
          payload
          |> Map.put("status", if(terminal?, do: "failed", else: "pending"))
          |> Map.put("attempts", attempts)
          |> Map.put("last_error", error)
          |> Map.put("started_at", nil)
          |> Map.put("available_at", nil)
          |> maybe_put_finished_at(terminal?, now)

        with :ok <- atomic_write_json(path, updated_payload),
             :ok <- maybe_archive_fs_failure(path, terminal?, queue_config) do
          {:ok,
           %{
             job
             | status: if(terminal?, do: "failed", else: "pending"),
               attempts: attempts,
               last_error: error,
               started_at: nil,
               available_at: nil,
               finished_at: if(terminal?, do: now, else: nil)
           }}
        end
      else
        {:error, _reason} = error -> error
        _other -> {:error, :invalid_queue_job}
      end
    end)
  end

  defp failed_job(job, reason, max_attempts) do
    attempts = normalize_fs_attempts(job.attempts) + 1
    terminal? = attempts >= max_attempts

    %{
      job
      | status: if(terminal?, do: "failed", else: "pending"),
        attempts: attempts,
        last_error: format_failure(reason),
        started_at: nil,
        available_at: nil,
        finished_at:
          if(terminal?, do: DateTime.utc_now() |> DateTime.truncate(:microsecond), else: nil)
    }
  end

  defp maybe_put_finished_at(payload, true, now),
    do: Map.put(payload, "finished_at", DateTime.to_iso8601(now))

  defp maybe_put_finished_at(payload, false, _now), do: Map.put(payload, "finished_at", nil)

  defp maybe_archive_fs_failure(path, false, _queue_config) do
    if Path.extname(path) == ".running",
      do: File.rename(path, Path.rootname(path) <> ".json"),
      else: :ok
  end

  defp maybe_archive_fs_failure(path, true, queue_config) do
    failed_root = Path.join(queue_root(queue_config), "failed")

    with :ok <- File.mkdir_p(failed_root) do
      File.rename(path, Path.join(failed_root, Path.basename(Path.rootname(path)) <> ".json"))
    end
  end

  defp validated_fs_job_path(job, queue_config) do
    with path when is_binary(path) <- get_in(job.driver_meta || %{}, [:path]),
         expanded <- Path.expand(path),
         root <- queue_root(queue_config),
         true <- Path.dirname(expanded) == root,
         ext when ext in [".json", ".running"] <- Path.extname(expanded),
         {:ok, %File.Stat{type: :regular}} <- File.lstat(expanded) do
      {:ok, expanded}
    else
      _other -> {:error, :invalid_job_path}
    end
  end

  defp atomic_write_json(path, payload) do
    temporary_path = path <> ".tmp-#{System.unique_integer([:positive])}"

    with {:ok, encoded} <- Jason.encode(payload),
         :ok <- File.write(temporary_path, encoded, [:binary, :exclusive]),
         :ok <- File.rename(temporary_path, path) do
      :ok
    else
      {:error, _reason} = error ->
        _ = File.rm(temporary_path)
        error
    end
  end

  defp normalize_max_attempts(value) when is_integer(value) and value > 0, do: min(value, 100)
  defp normalize_max_attempts(_value), do: 3

  defp normalize_fs_attempts(value) when is_integer(value) and value >= 0, do: value
  defp normalize_fs_attempts(_value), do: 0

  defp normalize_fs_error(value) when is_binary(value), do: String.slice(value, 0, 2_000)
  defp normalize_fs_error(_value), do: nil

  defp format_failure(reason),
    do: reason |> inspect(limit: 20, printable_limit: 1_500) |> String.slice(0, 2_000)

  defp project_root do
    case Application.get_env(:eirinchan, :instance_config_path) do
      path when is_binary(path) -> Path.expand("..", Path.dirname(path))
      _ -> File.cwd!()
    end
  end
end
