defmodule Eirinchan.Bans.Evasion do
  @moduledoc "Extend a matched posting ban to a new address without widening its board scope."

  require Logger
  require Ecto.Query
  alias Eirinchan.{Bans, ClientMetadata, IpMatching, Repo}

  @internal ~w(0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16
               172.16.0.0/12 192.168.0.0/16 224.0.0.0/3 ::/128 ::1/128 fc00::/7 fe80::/10 ff00::/8)
  @tool ~r/\A(?:curl|wget|httpie|python-requests|python-httpx|python-urllib|go-http-client|libwww-perl|http\.rb|mastodon|facebookexternalhit|facebot|facebook|meta-externalagent)(?:[\/\s;]|$)/i
  @facebook ~r/\[FB(?:AN|AV)\//i

  def unusual_agent?(value) do
    case ClientMetadata.user_agent(value) do
      nil -> false
      agent -> Regex.match?(@tool, agent) or Regex.match?(@facebook, agent)
    end
  end

  def record(remote_ip, opts, bans) do
    agent = ClientMetadata.user_agent(opts[:user_agent])

    with ip when not is_nil(ip) <- IpMatching.normalize_ip(remote_ip),
         false <- IpMatching.match?(ip, @internal),
         source when not is_nil(source) <- source(bans, ip, opts[:cookie_refs], agent) do
      address = ip |> :inet.ntoa() |> to_string()
      targets = [{:ip_subnet, address, "VPN"}]

      targets =
        if unusual_agent?(agent),
          do: [{:user_agent, agent, "Ban Evasion"} | targets],
          else: targets

      missing = Enum.reject(targets, &covered?(&1, bans, source.board_id))
      if missing != [], do: persist(source, missing)
    end
  end

  # A retry from the original network is not evasion. An automatic agent-only
  # ban cannot propagate to other visitors using the same software.
  defp source(bans, ip, refs, agent) do
    bans
    |> Enum.filter(fn ban ->
      (ban.cookie_ref in refs or
         (is_binary(ban.ip_subnet) and is_binary(agent) and ban.user_agent == agent)) and
        not IpMatching.match?(ip, ban.ip_subnet)
    end)
    |> Enum.min_by(&is_integer(&1.board_id), fn -> nil end)
  end

  defp covered?({field, value, _}, bans, scope) do
    Enum.any?(bans, fn ban ->
      is_nil(ban.expires_at) and ban.board_id in [nil, scope] and Map.fetch!(ban, field) == value
    end)
  end

  defp persist(source, targets) do
    # Serialize only new targets. Recheck after waiting for a concurrent
    # upload check or submission, and respect moderator edits to the source.
    Repo.transaction(fn ->
      Repo.query!("SELECT pg_advisory_xact_lock(21874, 901)")
      current = Repo.get(Bans.Ban, source.id)

      if current && current.updated_at == source.updated_at && Bans.active?(current) do
        for {field, value, reason} = target <- targets do
          existing = Repo.all(Ecto.Query.where(Bans.Ban, ^[{field, value}, active: true]))

          unless covered?(target, existing, source.board_id) do
            case Bans.create_ban(%{field => value, board_id: source.board_id, reason: reason}) do
              {:ok, _} -> :ok
              {:error, _} -> Repo.rollback(:invalid_target)
            end
          end
        end
      end
    end)
    |> case do
      {:ok, _} -> :ok
      {:error, _} -> Logger.warning("Could not persist posting evasion bans")
    end
  rescue
    _ in [Postgrex.Error, DBConnection.ConnectionError] ->
      Logger.warning("Database unavailable while recording posting evasion")
  end
end
