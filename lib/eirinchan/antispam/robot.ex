defmodule Eirinchan.Antispam.Robot do
  @moduledoc "Optional Vichan unoriginal-content check, accounted once at final admission."
  import Ecto.Query

  def check(_, _, %{robot_enable: false}, _, _), do: :ok
  def check(_, _, _, _, true), do: :ok

  def check(repo, post, config, now, _) do
    ip = post.ip_subnet

    {count, last} =
      if config.robot_mute && ip do
        cutoff = cutoff(config, now)

        repo.one(
          from(m in "robot_mutes",
            where: m.ip_subnet == ^ip and m.inserted_at >= ^cutoff,
            select: {count(), type(max(m.inserted_at), :utc_datetime_usec)}
          )
        )
      else
        {0, nil}
      end

    cond do
      last && DateTime.diff(now, last) < delay(config, count) ->
        reject(config.error.youaremuted, delay(config, count) - DateTime.diff(now, last))

      post.body != "" and original?(repo, post.body, config) ->
        :ok

      config.robot_mute && ip ->
        repo.insert_all("robot_mutes", [%{ip_subnet: ip, inserted_at: now}])
        reject(config.error.muted, delay(config, count + 1))

      true ->
        {:error, {:filter_rejected, config.error.unoriginal}}
    end
  end

  defp reject(message, seconds),
    do: {:error, {:filter_rejected, String.replace(message, "%d", to_string(seconds))}}

  defp delay(config, count), do: Integer.pow(config.robot_mute_multiplier, min(count, 32))

  defp cutoff(config, now),
    do: DateTime.add(now, -Map.get(config, :robot_mute_hour, 336) * 3600, :second)

  def purge(repo, config) do
    cutoff = cutoff(config, DateTime.utc_now())
    repo.delete_all(from(m in "robot_mutes", where: m.inserted_at < ^cutoff))
  end

  defp original?(repo, body, config) do
    letters = body |> String.downcase(:ascii) |> String.replace(~r/[^a-z]/, "")

    normalized =
      if config.robot_strip_repeating,
        do: String.replace(letters, ~r/(.)\1+/, "\\1"),
        else: letters

    {added, _} =
      repo.insert_all("robot_hashes", [%{hash: :crypto.hash(:sha256, normalized)}],
        on_conflict: :nothing
      )

    added == 1
  end
end
