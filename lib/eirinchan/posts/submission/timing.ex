defmodule Eirinchan.Posts.Submission.Timing do
  @moduledoc false

  @threshold_us 750_000

  def log(submission, failed, reason, pruning \\ 0, dispatch \\ 0) do
    total = System.monotonic_time(:microsecond) - submission.started

    if total >= @threshold_us do
      data = metrics(submission.timings)
      entries = Map.get(submission.attrs, "__upload_entries__", [])
      outcome = if is_atom(reason), do: Atom.to_string(reason), else: "changeset"

      details = %{
        board: submission.board.uri,
        outcome: outcome,
        failure_stage: failed && Atom.to_string(failed),
        total_ms: ms(total),
        generation_strategy: submission.config.generation_strategy,
        pruning_ms: ms(pruning),
        build_dispatch_ms: ms(dispatch),
        upload_count: length(entries),
        video_upload: Enum.any?(entries, &(Map.get(&1.metadata, :ext) in [".webm", ".mp4"]))
      }

      Eirinchan.LogSystem.log(
        :info,
        "post.performance",
        "post.performance",
        Map.merge(details, data),
        submission.config
      )
    end
  end

  # Keep the existing log field names and aggregate before rounding.
  def metrics(times) do
    guards = sum(times, [:request_guards, :thread_lock, :abuse_guards])
    antispam = sum(times, [:antispam, :attempt_accounting])
    base = sum(times, [:validation_base, :upload_preflight, :media_validation])
    queries = sum(times, [:dnsbl, :thread_lookup, :reply_limit, :image_limit, :duplicate_upload])
    metadata = Map.get(times, :metadata, 0)

    %{
      upload_prepare_ms: ms(times[:upload_prepare]),
      validation_ms: ms(guards + metadata + antispam + base + queries),
      request_guards_ms: ms(guards),
      metadata_ms: ms(metadata),
      antispam_ms: ms(antispam),
      validation_base_ms: ms(base),
      validation_queries_ms: ms(queries),
      dnsbl_ms: ms(times[:dnsbl]),
      thread_lookup_ms: ms(times[:thread_lookup]),
      reply_limit_ms: ms(times[:reply_limit]),
      image_limit_ms: ms(times[:image_limit]),
      duplicate_upload_ms: ms(times[:duplicate_upload]),
      persistence_ms: times[:persistence] && ms(times.persistence)
    }
  end

  defp sum(times, names), do: Enum.reduce(names, 0, &(Map.get(times, &1, 0) + &2))
  defp ms(us), do: round((us || 0) / 1000)
end
