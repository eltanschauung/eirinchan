defmodule EirinchanWeb.IpAccessAuthController do
  use EirinchanWeb, :controller

  alias Eirinchan.EventLog
  alias Eirinchan.IpAccessAuth
  alias Eirinchan.IpAccessAuthThrottle
  alias Eirinchan.Settings
  alias Eirinchan.SiteContact
  alias EirinchanWeb.AccessCookie
  alias EirinchanWeb.PublicControllerHelpers
  alias EirinchanWeb.RequestMeta

  def show(conn, %{"banned" => "1"}) do
    request = auth_request(conn)

    case Eirinchan.Bans.auth_ban_board(request) do
      nil -> page(conn, effective_config())
      board -> EirinchanWeb.PostController.auth_ban_page(conn, board, request)
    end
  end

  def show(conn, _params) do
    page(conn, effective_config())
  end

  defp page(conn, config, opts \\ []) do
    conn =
      conn
      |> put_private(:skip_public_document_cache, true)
      |> put_resp_header("cache-control", "private, no-store")

    if inline?(conn) do
      if opts[:success],
        do: json(conn, %{redirect: redirect_url(conn)}),
        else: json(conn, %{error: opts[:error]})
    else
      conn
      |> put_root_layout(false)
      |> render(:show,
        layout: false,
        title: config.title,
        message: config.message,
        auth_path: request_path(conn, config),
        redirect_url: redirect_url(conn),
        error: opts[:error],
        success: opts[:success] || false,
        primary_stylesheet: PublicControllerHelpers.primary_stylesheet(conn),
        primary_stylesheet_id: "stylesheet",
        public_shell: true,
        body_data_stylesheet: PublicControllerHelpers.data_stylesheet(conn),
        asset_version: conn.assigns[:asset_version],
        contact_email: SiteContact.email()
      )
    end
  end

  defp inline?(conn) do
    conn.method == "POST" and get_req_header(conn, "x-eirinchan-auth") == ["inline"]
  end

  defp auth_request(conn) do
    RequestMeta.access_identity(conn)
    |> Map.put(:user_agent, List.first(get_req_header(conn, "user-agent")))
  end

  def create(conn, _params) do
    request = auth_request(conn)

    case Eirinchan.Bans.auth_ban_board(request) do
      nil ->
        authenticate(conn, request)

      board ->
        if inline?(conn) do
          conn
          |> put_resp_header("cache-control", "private, no-store")
          |> put_status(:forbidden)
          |> json(%{banned: true})
        else
          EirinchanWeb.PostController.auth_ban_page(conn, board, request)
        end
    end
  end

  defp authenticate(conn, request) do
    password =
      case conn.body_params do
        %{"password" => value} -> value
        %{"access_code" => value} -> value
        _ -> nil
      end

    config = effective_config()
    ip = RequestMeta.effective_remote_ip(conn)

    case IpAccessAuthThrottle.acquire(ip, config) do
      {:ok, lease} ->
        try do
          result =
            IpAccessAuth.authorize(ip, password, config,
              previous: request.access_session,
              cookie_ref: Eirinchan.BanCookie.target(request),
              config: Settings.effective_instance_config()
            )

          handle_authorization(conn, result, config, ip)
        after
          IpAccessAuthThrottle.release(lease)
        end

      {:error, :unavailable} ->
        render_error(
          conn,
          config,
          "Authentication is temporarily unavailable.",
          :service_unavailable
        )

      {:error, retry_after} when is_integer(retry_after) ->
        log_attempt(conn, "auth.ip_access.rejected", "rate_limited")

        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> render_error(config, "Too many attempts. Try again later.", :too_many_requests)
    end
  end

  defp handle_authorization(conn, result, config, ip) do
    case result do
      {:ok, token} ->
        IpAccessAuthThrottle.clear(ip)
        log_attempt(conn, "auth.ip_access.granted", "granted", :info)

        conn |> AccessCookie.put(token) |> page(config, success: true)

      {:error, :password_required} ->
        log_attempt(conn, "auth.ip_access.rejected", "password_required")
        render_error(conn, config, "Password is required.")

      {:error, :invalid_password} ->
        case IpAccessAuthThrottle.record_failure(ip, config) do
          :ok ->
            log_attempt(conn, "auth.ip_access.rejected", "invalid_password")
            render_error(conn, config, "Invalid password.")

          {:error, retry_after} ->
            log_attempt(conn, "auth.ip_access.rejected", "rate_limited")

            conn
            |> put_resp_header("retry-after", Integer.to_string(retry_after))
            |> render_error(
              config,
              "Too many attempts. Try again later.",
              :too_many_requests
            )
        end

      {:error, :invalid_ip} ->
        log_attempt(conn, "auth.ip_access.failed", "invalid_ip", :error)
        render_error(conn, config, "Unable to determine the client address.")

      {:error, reason} ->
        log_attempt(conn, "auth.ip_access.failed", reason, :error)
        render_error(conn, config, "Unable to update access list.")
    end
  end

  defp log_attempt(conn, event, outcome, level \\ :warning) do
    EventLog.log(
      conn,
      event,
      %{
        browser_id: RequestMeta.browser_ref(conn),
        browser_present: is_binary(RequestMeta.browser_ref(conn)),
        network_id: network_id(conn),
        outcome: outcome,
        status: if(outcome == "granted", do: "passed", else: "failed")
      },
      level
    )
  end

  defp network_id(conn) do
    conn
    |> RequestMeta.effective_remote_ip()
    |> IpAccessAuth.subnet_for_ip()
    |> case do
      {:ok, subnet} -> EventLog.subject_id(subnet, :ip_access_audit_subnet)
      _error -> nil
    end
  end

  defp render_error(conn, config, message, status \\ :unprocessable_entity) do
    conn |> put_status(status) |> page(config, error: message)
  end

  defp effective_config do
    instance_config = Settings.current_instance_config()

    instance_config
    |> Map.get(:ip_access_auth, %{})
    |> Map.put(:passwords, Map.get(instance_config, :ip_access_passwords, []))
    |> IpAccessAuth.effective_config()
  end

  defp request_path(conn, config) do
    conn.assigns[:ip_access_auth_request_path] || IpAccessAuth.auth_path(config)
  end

  defp redirect_url(%{body_params: %{"return_to" => path}} = conn) when is_binary(path),
    do: safe_referer_path(conn, path)

  defp redirect_url(conn) do
    case List.first(get_req_header(conn, "referer")) do
      value when is_binary(value) and value != "" -> safe_referer_path(conn, value)
      _ -> "/"
    end
  end

  defp safe_referer_path(conn, value) do
    uri = URI.parse(value)

    cond do
      not safe_path?(uri.path || "/") ->
        "/"

      local_path?(uri, value) ->
        relative_uri(uri)

      same_origin?(conn, uri) ->
        relative_uri(uri)

      true ->
        "/"
    end
  rescue
    _ -> "/"
  end

  # Browsers normalize dot segments before resolving the redirect destination.
  defp safe_path?(path) do
    path = URI.decode(path)

    not String.contains?(path, ["//", "\\", "\r", "\n", "\0"]) and
      not Enum.any?(String.split(path, "/"), &(&1 in [".", ".."]))
  end

  defp local_path?(%URI{scheme: nil, host: nil, userinfo: nil}, value) do
    String.starts_with?(value, "/") and
      not String.starts_with?(value, "//") and
      not String.contains?(value, ["\\", "\r", "\n", "\0"])
  end

  defp local_path?(_uri, _value), do: false

  defp same_origin?(conn, %URI{scheme: scheme, host: host, userinfo: nil} = uri)
       when scheme in ["http", "https"] and is_binary(host) do
    String.downcase(host) == String.downcase(conn.host) and
      scheme == Atom.to_string(conn.scheme) and
      effective_port(uri) == effective_port(conn.scheme, conn.port)
  end

  defp same_origin?(_conn, _uri), do: false

  defp effective_port(%URI{scheme: scheme, port: nil}), do: default_port(scheme)
  defp effective_port(%URI{port: port}), do: port

  defp effective_port(scheme, port) when port in [80, 443],
    do: default_port(Atom.to_string(scheme))

  defp effective_port(_scheme, port), do: port

  defp default_port("http"), do: 80
  defp default_port("https"), do: 443
  defp default_port(_scheme), do: nil

  defp relative_uri(uri) do
    path = if is_binary(uri.path) and String.starts_with?(uri.path, "/"), do: uri.path, else: "/"
    URI.to_string(%URI{path: path, query: uri.query, fragment: uri.fragment})
  end
end
