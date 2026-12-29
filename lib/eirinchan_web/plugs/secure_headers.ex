defmodule EirinchanWeb.Plugs.SecureHeaders do
  @moduledoc false

  import Plug.Conn

  @headers [
    {"x-frame-options", "SAMEORIGIN"},
    {"x-content-type-options", "nosniff"},
    {"referrer-policy", "strict-origin-when-cross-origin"},
    {"x-permitted-cross-domain-policies", "none"}
  ]

  @content_security_policy Enum.join(
                             [
                               "default-src 'self'",
                               "base-uri 'none'",
                               "object-src 'none'",
                               "frame-ancestors 'self'",
                               "form-action 'self'",
                               "script-src 'self' blob: 'wasm-unsafe-eval'",
                               "style-src 'self' 'unsafe-inline'",
                               "img-src 'self' data: blob: https:",
                               "media-src 'self' blob: https:",
                               "font-src 'self' data:",
                               "connect-src 'self' https: wss:",
                               "frame-src https:",
                               "worker-src 'self' blob:",
                               "manifest-src 'self'"
                             ],
                             "; "
                           )

  @permissions_policy [
    "accelerometer=()",
    "autoplay=(self)",
    "camera=()",
    "display-capture=()",
    "fullscreen=(self)",
    "geolocation=()",
    "gyroscope=()",
    "magnetometer=()",
    "microphone=()",
    "payment=()",
    "usb=()"
  ]

  def init(opts), do: opts

  def call(conn, _opts) do
    conn =
      conn
      |> put_standard_headers()
      |> put_resp_header("content-security-policy", @content_security_policy)
      |> put_resp_header("permissions-policy", Enum.join(@permissions_policy, ", "))

    case conn.path_info do
      ["manage" | _] -> protect_management(conn)
      ["codemap"] -> protect_management(conn)
      ["mod.php"] -> protect_management(conn)
      _ -> conn
    end
  end

  defp protect_management(conn) do
    conn =
      conn
      |> put_resp_header("x-frame-options", "DENY")
      |> put_resp_header("referrer-policy", "same-origin")
      |> put_resp_header(
        "content-security-policy",
        String.replace(
          @content_security_policy,
          "frame-ancestors 'self'",
          "frame-ancestors 'none'"
        )
      )
      |> register_before_send(&put_resp_header(&1, "cache-control", "no-store"))

    # Signed legacy actions are GET links. Reject speculative browser loads
    # as well as cross-origin requests even when they carry a valid token.
    legacy = conn.path_info == ["mod.php"]
    write = conn.method not in ["GET", "HEAD", "OPTIONS"]

    cond do
      legacy and (conn.method != "GET" or prefetch?(conn)) -> reject(conn)
      (legacy or write) and not same_origin?(conn) -> reject(conn)
      true -> conn
    end
  end

  defp prefetch?(conn) do
    Enum.any?(["purpose", "sec-purpose", "x-moz"], fn header ->
      Enum.any?(get_req_header(conn, header), &String.contains?(String.downcase(&1), "prefetch"))
    end)
  end

  # Older browsers and API clients may omit both browser-controlled headers.
  # All existing CSRF, role and signed-action checks still apply.
  defp same_origin?(conn) do
    get_req_header(conn, "sec-fetch-site") in [[], ["same-origin"]] and
      case get_req_header(conn, "origin") do
        [] ->
          true

        [origin] ->
          external = EirinchanWeb.Endpoint.struct_url()

          case URI.new(origin) do
            {:ok,
             %URI{
               host: host,
               scheme: scheme,
               port: port,
               userinfo: nil,
               path: nil,
               query: nil,
               fragment: nil
             }}
            when is_binary(host) ->
              String.downcase(host) == String.downcase(conn.host) and
                ({scheme, port} == {external.scheme, external.port} or
                   (external.scheme != "https" and
                      {scheme, port} == {Atom.to_string(conn.scheme), conn.port}))

            _ ->
              false
          end

        _ ->
          false
      end
  end

  defp reject(conn), do: conn |> send_resp(:forbidden, "Forbidden") |> halt()

  defp put_standard_headers(conn) do
    Enum.reduce(@headers, conn, fn {key, value}, acc ->
      put_resp_header(acc, key, value)
    end)
  end
end
