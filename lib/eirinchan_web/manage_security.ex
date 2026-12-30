defmodule EirinchanWeb.ManageSecurity do
  import Plug.Conn
  alias Eirinchan.ManageLoginThrottle
  alias Eirinchan.Moderation
  alias Eirinchan.Moderation.ModUser

  # The encrypted Plug session alone must not grant moderator access. Keep
  # the companion secret out of session data, templates and API responses.
  @production Application.compile_env(:eirinchan, :environment) == :prod
  @proof_cookie if(@production, do: "__Host-eirinchan_mod_proof", else: "eirinchan_mod_proof")
  @proof_options [http_only: true, secure: @production, same_site: "Lax", path: "/"]

  def valid_browser_proof?(conn) do
    with proof when is_binary(proof) and byte_size(proof) == 32 <-
           conn.req_cookies[@proof_cookie],
         digest when is_binary(digest) and byte_size(digest) == 32 <-
           get_session(conn, :moderator_proof_digest) do
      Plug.Crypto.secure_compare(digest, :crypto.hash(:sha256, proof))
    else
      _ -> false
    end
  end

  def establish_session(conn, user, remote_ip) do
    Plug.CSRFProtection.delete_csrf_token()
    issued_at = current_session_issued_at()
    proof = generate_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
    |> put_resp_cookie(@proof_cookie, proof, @proof_options)
    |> put_session(:moderator_proof_digest, :crypto.hash(:sha256, proof))
    |> put_session(:moderator_user_id, user.id)
    |> put_session(:secure_manage_token, generate_token())
    |> put_session(:moderator_session_fingerprint, session_fingerprint(user))
    |> put_session(:moderator_login_ip, ip_fingerprint(remote_ip))
    |> put_session(:moderator_session_issued_at, issued_at)
    |> put_session(:moderator_session_last_seen_at, issued_at)
  end

  def end_session(conn) do
    if user = conn.assigns[:current_moderator], do: Moderation.revoke_session(user)
    Plug.CSRFProtection.delete_csrf_token()
    conn
    |> delete_resp_cookie(@proof_cookie, @proof_options)
    |> clear_session()
    |> configure_session(drop: true)
  end

  # Credentials must come from a parsed body. Bound work before normalization
  # and password verification, including for imported credentials.
  def credentials(%{body_params: %{"username" => name, "password" => password}})
      when is_binary(name) and byte_size(name) in 1..4096 and
             is_binary(password) and byte_size(password) in 1..65536 do
    if String.valid?(name) and String.valid?(password), do: {name, password}, else: {"", ""}
  end

  def credentials(_), do: {"", ""}

  def confirm_password(%{body_params: %{"current_password" => password}} = conn, actor)
      when is_binary(password) and byte_size(password) in 1..65536 do
    config = Eirinchan.Settings.current_instance_config()
    ip = EirinchanWeb.RequestMeta.effective_remote_ip(conn)

    case ManageLoginThrottle.acquire(actor.username, ip, config) do
      {:ok, lease} ->
        try do
          if String.valid?(password) and ModUser.verify_password(actor, password) do
            :ok
          else
            ManageLoginThrottle.record_failure(actor.username, ip, config)
            :invalid
          end
        after
          ManageLoginThrottle.release(lease)
        end

      {:error, _} ->
        :limited
    end
  end

  def confirm_password(_, _), do: :invalid

  def generate_token do
    :crypto.strong_rand_bytes(24) |> Base.url_encode64(padding: false)
  end

  def session_fingerprint(%ModUser{} = user) do
    secret = endpoint_secret_key_base()

    payload =
      Enum.join(
        [
          user.id,
          user.password_hash || "",
          user.role || "",
          user.session_version
        ],
        ":"
      )

    :crypto.mac(:hmac, :sha256, secret, payload)
    |> Base.url_encode64(padding: false)
  end

  def ip_fingerprint(remote_ip) when is_tuple(remote_ip) do
    :inet.ntoa(remote_ip) |> to_string()
  end

  def ip_fingerprint(remote_ip) when is_binary(remote_ip), do: remote_ip
  def ip_fingerprint(_remote_ip), do: nil

  def current_session_issued_at do
    System.system_time(:second)
  end

  def session_expired?(issued_at, last_seen_at, config) do
    now = current_session_issued_at()
    idle_limit = max(Map.get(config, :mod_session_idle_minutes, 120), 1) * 60
    absolute_limit = max(Map.get(config, :mod_session_max_hours, 12), 1) * 60 * 60

    not is_integer(issued_at) or not is_integer(last_seen_at) or
      issued_at > last_seen_at or last_seen_at > now or
      now - issued_at >= absolute_limit or now - last_seen_at >= idle_limit
  end

  def refresh_session_activity?(last_seen_at) when is_integer(last_seen_at) do
    current_session_issued_at() - last_seen_at >= 60
  end

  def refresh_session_activity?(_), do: true

  def sign_action(nil, _value), do: nil

  def sign_action(session_token, value) when is_binary(session_token) do
    :crypto.mac(:hmac, :sha256, session_token, value)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 32)
  end

  def valid_action_token?(session_token, value, token)
      when is_binary(session_token) and is_binary(value) and is_binary(token) do
    expected = sign_action(session_token, value)
    provided = String.trim(token)

    byte_size(expected) == byte_size(provided) and
      Plug.Crypto.secure_compare(expected, provided)
  end

  def valid_action_token?(_, _, _), do: false

  defp endpoint_secret_key_base do
    EirinchanWeb.Endpoint.config(:secret_key_base) ||
      raise "endpoint secret_key_base is not configured"
  end
end
