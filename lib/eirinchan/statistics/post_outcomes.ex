defmodule Eirinchan.Statistics.PostOutcomes do
  @moduledoc "Daily posting outcomes from the existing hourly statistics snapshots."
  import Ecto.Query
  alias Eirinchan.Repo
  alias Eirinchan.Statistics.Snapshot

  @prefix "posting."
  @reasons ~w(accepted banned board_locked thread_locked thread_not_found invalid_referer
    invalid_post_mode invalid_captcha ipaccess ipaccess_time ipaccess_imagelim access_list
    dnsbl antispam poll_rate_limited invalid_poll multiple_polls poll_identity_required
    too_many_threads toomanylinks toomanycites toomanycross invalid_embed body_too_long
    name_too_long email_too_long subject_too_long embed_too_long password_too_long
    too_many_lines invalid_user_flag reply_hard_limit image_hard_limit invalid_video invalid_image
    image_too_large duplicate_post duplicate_thread duplicate_file sample_filename
    body_required file_required invalid_file_type mime_exploit file_too_large upload_failed
    media_busy changeset other)a

  # A successful eligibility check is not a post. Count only its denials, separately.
  def mark(conn, phase, reason, uploaded?) when phase in [:post, :check] do
    reason = if reason in @reasons, do: reason, else: :other
    kind = if uploaded?, do: :attachment, else: :text
    Plug.Conn.put_private(conn, :post_outcome, {phase, reason, kind})
  end

  def metrics(%{private: %{post_outcome: {phase, reason, kind}}, status: status}) do
    ["#{@prefix}#{phase}.#{reason}.#{status}.#{kind}"]
  end

  def metrics(_), do: []

  def monthly(now \\ DateTime.utc_now()) do
    today = DateTime.to_date(now)
    first = Date.add(today, -30)
    start = DateTime.new!(first, ~T[00:00:00], "Etc/UTC")

    Repo.all(
      from s in Snapshot,
        where: s.period_start >= ^start and s.period_start <= ^now,
        select:
          {s.period_start,
           fragment(
             "(SELECT jsonb_object_agg(key, value) FROM jsonb_each(?) WHERE key LIKE 'posting.%')",
             s.counters
           )}
    )
    |> summarize()
  end

  def summarize(snapshots) do
    rows =
      for {time, counters} <- snapshots,
          {@prefix <> suffix, n} <- counters || %{},
          [phase, reason, status, kind] <- [String.split(suffix, ".")],
          is_integer(n) and n > 0 do
        {DateTime.to_date(time), {phase, reason, status, kind}, n}
      end

    days =
      rows
      |> Enum.group_by(&elem(&1, 0))
      |> Enum.map(fn {date, events} -> {date, totals(events)} end)
      |> Enum.sort_by(&elem(&1, 0), {:desc, Date})

    %{days: days, total: totals(rows)}
  end

  defp totals(rows) do
    counts =
      Enum.reduce(rows, %{}, fn {_, key, count}, acc ->
        Map.update(acc, key, count, &(&1 + count))
      end)

    accepted =
      for {{"post", "accepted", _, _}, n} <- counts, reduce: 0 do
        sum -> sum + n
      end

    attempts =
      for {{"post", _, _, _}, n} <- counts, reduce: 0 do
        sum -> sum + n
      end

    blocked =
      for {{"check", _, _, _}, n} <- counts, reduce: 0 do
        sum -> sum + n
      end

    rejected = attempts - accepted
    rate = if attempts > 0, do: "#{Float.round(rejected * 100 / attempts, 1)}%", else: "—"

    %{
      accepted: accepted,
      rejected: rejected,
      blocked: blocked,
      rate: rate,
      breakdown: Enum.sort_by(counts, fn {key, n} -> {-n, key} end)
    }
  end
end
