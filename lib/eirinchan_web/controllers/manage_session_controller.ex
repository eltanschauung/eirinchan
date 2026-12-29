defmodule EirinchanWeb.ManageSessionController do
  use EirinchanWeb, :controller

  alias Eirinchan.EventLog
  alias Eirinchan.ManageLoginThrottle
  alias Eirinchan.Moderation
  alias EirinchanWeb.{ManageSecurity, ModerationAudit, RequestMeta}

  def create(conn, _params) do
    {username, password} = ManageSecurity.credentials(conn)
    config = current_config()
    remote_ip = RequestMeta.effective_remote_ip(conn)

    case ManageLoginThrottle.acquire(username, remote_ip, config) do
      {:ok, lease} ->
        try do
          case Moderation.authenticate(username, password) do
            {:ok, user} ->
              ManageLoginThrottle.clear(username, remote_ip)
              ModerationAudit.log(conn, "Logged in", moderator: user)

              conn
              |> ManageSecurity.establish_session(user, remote_ip)
              |> json(%{data: session_data(user)})

            {:error, :invalid_credentials} ->
              handle_failed_login(conn, username, remote_ip, config)
          end
        after
          ManageLoginThrottle.release(lease)
        end

      {:error, :unavailable} ->
        conn |> put_status(:service_unavailable) |> json(%{error: "authentication_unavailable"})

      {:error, retry_after} ->
        log_rejected_login(conn, username, "rate_limited")

        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> put_status(:too_many_requests)
        |> json(%{error: "rate_limited"})
    end
  end

  def show(conn, _params) do
    case conn.assigns[:current_moderator] do
      nil ->
        conn
        |> put_status(:unauthorized)
        |> json(%{error: "unauthorized"})

      user ->
        json(conn, %{data: session_data(user)})
    end
  end

  def delete(conn, _params) do
    ModerationAudit.log(conn, "Logged out")

    conn
    |> ManageSecurity.end_session()
    |> json(%{status: "ok"})
  end

  defp session_data(user) do
    %{
      id: user.id,
      username: user.username,
      role: user.role
    }
  end

  defp handle_failed_login(conn, username, remote_ip, config) do
    case ManageLoginThrottle.record_failure(username, remote_ip, config) do
      {:error, retry_after} ->
        log_rejected_login(conn, username, "rate_limited")

        conn
        |> put_resp_header("retry-after", Integer.to_string(retry_after))
        |> put_status(:too_many_requests)
        |> json(%{error: "rate_limited"})

      :ok ->
        log_rejected_login(conn, username, "invalid_credentials")

        conn
        |> put_status(:unauthorized)
        |> json(%{error: "invalid_credentials"})
    end
  end

  defp log_rejected_login(conn, username, outcome) do
    EventLog.log(conn, "auth.manage.rejected", %{
      outcome: outcome,
      username_id: EventLog.subject_id(username, :manage_login_username)
    })
  end

  defp current_config do
    Eirinchan.Settings.current_instance_config()
  end
end
