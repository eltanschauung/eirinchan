defmodule EirinchanWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use EirinchanWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint EirinchanWeb.Endpoint

      use EirinchanWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import EirinchanWeb.ConnCase
      import Eirinchan.BoardsFixtures
      import Eirinchan.ModerationFixtures
      import Eirinchan.PostsFixtures
      import Eirinchan.UploadsFixtures
    end
  end

  setup tags do
    Eirinchan.DataCase.setup_sandbox(tags)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  def login_moderator(conn, moderator) do
    proof = EirinchanWeb.ManageSecurity.generate_token()
    conn = Plug.Test.put_req_cookie(conn, "eirinchan_mod_proof", proof)
    secure_manage_token = EirinchanWeb.ManageSecurity.generate_token()
    session_fingerprint = EirinchanWeb.ManageSecurity.session_fingerprint(moderator)
    login_ip = EirinchanWeb.ManageSecurity.ip_fingerprint(conn.remote_ip)
    issued_at = EirinchanWeb.ManageSecurity.current_session_issued_at()

    Phoenix.ConnTest.init_test_session(conn,
      moderator_user_id: moderator.id,
      moderator_proof_digest: :crypto.hash(:sha256, proof),
      secure_manage_token: secure_manage_token,
      moderator_session_fingerprint: session_fingerprint,
      moderator_login_ip: login_ip,
      moderator_session_issued_at: issued_at,
      moderator_session_last_seen_at: issued_at
    )
  end

  def put_secure_manage_token(conn) do
    token = Plug.Conn.get_session(conn, :secure_manage_token)
    Plug.Conn.put_req_header(conn, "x-secure-token", token)
  end

  def browser_token(seed \\ "browser-token") when is_binary(seed) do
    :sha256
    |> :crypto.hash(seed)
    |> binary_part(0, 24)
    |> Base.url_encode64(padding: false)
  end

  def with_instance_config(config, fun) when is_map(config) and is_function(fun, 0) do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-instance-config-#{System.unique_integer([:positive])}.json"
      )

    File.write!(path, Jason.encode!(config))

    try do
      Application.put_env(:eirinchan, :instance_config_path, path)
      fun.()
    after
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end
  end
end
