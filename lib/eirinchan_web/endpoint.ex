defmodule EirinchanWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :eirinchan

  # Keep production session cookies host-only even when sibling origins
  # under the same parent domain serve independently administered content.
  @production Application.compile_env(:eirinchan, :environment) == :prod
  @session_options [
    store: :cookie,
    key: if(@production, do: "__Host-_eirinchan_key", else: "_eirinchan_key"),
    path: "/",
    signing_salt: "3xPU2tNX",
    encryption_salt: "YKr0Mq0s",
    http_only: true,
    secure: @production,
    same_site: "Lax"
  ]

  # socket "/live", Phoenix.LiveView.Socket,
  #   websocket: [connect_info: [session: @session_options]],
  #   longpoll: [connect_info: [session: @session_options]]

  # Serve at "/" the static files from "priv/static" directory.
  #
  # You should set gzip to true if you are running phx.digest
  # when deploying your static files in production.
  plug Plug.RequestId
  plug EirinchanWeb.Plugs.GoAwayStatistics
  plug EirinchanWeb.Plugs.RequireCanonicalHost
  plug EirinchanWeb.Plugs.AccessLog

  plug Plug.Static,
    at: "/",
    from: :eirinchan,
    gzip: false,
    headers: {EirinchanWeb.CacheControl, :static_headers, []},
    only: EirinchanWeb.static_paths()

  # Code reloading can be explicitly enabled under the
  # :code_reloader configuration of your endpoint.
  if code_reloading? do
    socket "/phoenix/live_reload/socket", Phoenix.LiveReloader.Socket
    plug Phoenix.LiveReloader
    plug Phoenix.CodeReloader
    plug Phoenix.Ecto.CheckRepoStatus, otp_app: :eirinchan
  end

  # The dedicated Combined access log owns successful request logging. Phoenix
  # still records exceptions, without duplicating a start/stop pair per request.
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint], log: false

  plug EirinchanWeb.Plugs.RuntimeParsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug :reject_legacy_head
  plug Plug.Head
  plug Plug.Session, @session_options
  plug EirinchanWeb.Plugs.PublicDocumentCache
  plug EirinchanWeb.Plugs.IpAccessAuthRewrite
  plug EirinchanWeb.Router

  # Plug.Head would dispatch HEAD as GET, including signed moderation links.
  defp reject_legacy_head(%{method: "HEAD", path_info: ["mod.php"]} = conn, _opts),
    do: conn |> Plug.Conn.send_resp(405, "") |> Plug.Conn.halt()

  defp reject_legacy_head(conn, _opts), do: conn
end
