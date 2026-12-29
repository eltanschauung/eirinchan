defmodule Eirinchan.Antispam.Redirects do
  @moduledoc "Bounded, opt-in URL expansion. Only public IPv4 destinations on standard ports."
  @timeout 1000

  def destinations(text) do
    Regex.scan(~r{https?://[^\s<>()"']+}iu, text)
    |> Enum.take(5)
    |> Enum.uniq()
    |> Task.async_stream(fn [url] -> trace(url, 3) end,
      timeout: 3000,
      on_timeout: :kill_task,
      max_concurrency: 5
    )
    |> Enum.flat_map(fn
      {:ok, url} when is_binary(url) -> [url]
      _ -> []
    end)
  end

  defp trace(url, 0), do: url

  defp trace(url, hops) do
    with {:ok, uri} <- URI.new(url),
         true <- allowed?(uri),
         {:ok, ips} <- :inet.getaddrs(String.to_charlist(uri.host), :inet),
         ip when not is_nil(ip) <- Enum.find(ips, &public?/1),
         {:ok, location} <- head(uri, ip) do
      trace(URI.merge(uri, location) |> URI.to_string(), hops - 1)
    else
      _ -> url
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp allowed?(uri) do
    {uri.scheme, uri.port} in [{"https", 443}, {"http", 80}] and is_nil(uri.userinfo) and
      is_binary(uri.host) and Regex.match?(~r/\A[a-zA-Z0-9.-]+\z/, uri.host)
  end

  def public?({a, b, c, _}) do
    a not in [0, 10, 127] and {a, b, c} != {168, 63, 129} and a < 224 and
      not (a == 100 and b in 64..127) and
      not (a == 169 and b == 254) and not (a == 172 and b in 16..31) and
      not (a == 192 and (b in [0, 168] or {b, c} == {88, 99})) and
      not (a == 198 and (b in [18, 19] or {b, c} == {51, 100})) and
      {a, b, c} != {203, 0, 113}
  end

  def public?(_), do: false

  # Pin the resolved address for the actual connection, including every hop.
  defp head(uri, ip) do
    {transport, options} =
      if uri.scheme == "https" do
        {:ssl,
         [
           verify: :verify_peer,
           cacerts: :public_key.cacerts_get(),
           server_name_indication: String.to_charlist(uri.host),
           customize_hostname_check: [
             match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
           ]
         ]}
      else
        {:gen_tcp, []}
      end

    opts = [:binary, active: false, packet: :http_bin, packet_size: 8192] ++ options

    with {:ok, socket} <- transport.connect(ip, uri.port, opts, @timeout) do
      try do
        path = (uri.path || "/") <> if(uri.query, do: "?" <> uri.query, else: "")

        with :ok <-
               transport.send(socket, [
                 "HEAD ",
                 path,
                 " HTTP/1.1\r\nHost: ",
                 uri.host,
                 "\r\nConnection: close\r\n\r\n"
               ]),
             {:ok, {:http_response, _, status, _}} when status in [301, 302, 303, 307, 308] <-
               transport.recv(socket, 0, @timeout) do
          location(transport, socket, 40)
        else
          _ -> :error
        end
      after
        transport.close(socket)
      end
    end
  end

  defp location(_, _, 0), do: :error

  defp location(transport, socket, left) do
    case transport.recv(socket, 0, @timeout) do
      {:ok, {:http_header, _, :Location, _, value}} -> {:ok, value}
      {:ok, {:http_header, _, _, _, _}} -> location(transport, socket, left - 1)
      _ -> :error
    end
  end
end
