defmodule EirinchanWeb.AccessCookie do
  @moduledoc false
  import Plug.Conn
  alias Eirinchan.AccessSession
  alias EirinchanWeb.CookiePolicy

  @secure Application.compile_env(:eirinchan, :environment) == :prod
  @name if @secure, do: "__Host-eirinchan_access", else: "eirinchan_access"

  def read(conn) do
    conn
    |> fetch_cookies()
    |> Map.fetch!(:req_cookies)
    |> Map.get(@name)
    |> AccessSession.resolve()
  end

  def put(conn, token) do
    opts = CookiePolicy.browser_identity(AccessSession.lifetime())

    put_resp_cookie(
      conn,
      @name,
      token,
      Keyword.put(opts, :secure, @secure or conn.scheme == :https)
    )
  end
end
