defmodule Eirinchan.AccessSession do
  @moduledoc "Browser grants. Only the digest of the bearer token reaches storage."
  use Ecto.Schema
  import Ecto.Query
  alias Eirinchan.{ClientMetadata, IpMatching, Repo}

  @lifetime 365 * 24 * 60 * 60
  @primary_key {:digest, :binary, autogenerate: false, redact: true}
  @derive {Inspect, only: [:authenticated_at, :expires_at, :post_count]}
  schema "access_sessions" do
    field :ip, :string, redact: true
    field :cookie_ref, :string, redact: true
    field :country_code, :string
    field :password, :string, redact: true
    field :authenticated_at, :utc_datetime_usec
    field :expires_at, :utc_datetime_usec
    field :post_count, :integer, default: 0
  end

  def lifetime, do: @lifetime

  def issue(ip, password, opts) do
    with {:ok, address} <- IpMatching.parse_ip(ip) do
      repo = Keyword.get(opts, :repo, Repo)

      country =
        ClientMetadata.country_code(%{remote_ip: address}, Keyword.get(opts, :config, %{}))

      token = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
      now = DateTime.utc_now()

      repo.transaction(fn ->
        previous = lock_session(Keyword.get(opts, :previous), repo)

        renewed =
          if previous && String.downcase(previous.password) == String.downcase(password),
            do: previous

        if previous, do: repo.delete!(previous, log: false)

        repo.insert!(
          %__MODULE__{
            digest: digest(token),
            cookie_ref: Keyword.get(opts, :cookie_ref),
            ip: address |> :inet.ntoa() |> to_string(),
            password: password,
            country_code: country,
            authenticated_at: if(renewed, do: renewed.authenticated_at, else: now),
            expires_at: DateTime.add(now, @lifetime, :second),
            post_count: if(renewed, do: renewed.post_count, else: 0)
          },
          log: false
        )

        token
      end)
    else
      _ -> {:error, :invalid_ip}
    end
  end

  # Never pass a password or bearer token through the public request map.
  def resolve(token) when is_binary(token) and byte_size(token) == 43 do
    Repo.one(
      from(s in active(digest(token)),
        select: struct(s, [:digest, :authenticated_at, :cookie_ref])
      ),
      log: false
    )
  end

  def resolve(_), do: nil

  def lock_session(nil, _repo), do: nil

  def lock_session(%__MODULE__{digest: key}, repo) do
    repo.one(from(s in active(key), lock: "FOR UPDATE"), log: false)
  end

  defp active(key) do
    from s in __MODULE__, where: s.digest == ^key and s.expires_at > ^DateTime.utc_now()
  end

  defp digest(token), do: :crypto.hash(:sha256, token)
end
