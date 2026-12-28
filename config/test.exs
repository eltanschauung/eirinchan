import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
config :eirinchan, Eirinchan.Repo,
  url:
    System.get_env("TEST_DATABASE_URL") ||
      "ecto://localhost/eirinchan_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

test_root =
  System.get_env("EIRINCHAN_TEST_ROOT") || Path.expand("../_build/test/state", __DIR__)

config :eirinchan,
  build_output_root: Path.join(test_root, "build"),
  instance_config_path: Path.join(test_root, "settings.json"),
  geoip2_database_path: Path.join(test_root, "geoip.mmdb"),
  quarantine_invalid_upload_root: Path.join(test_root, "invalid_uploads"),
  access_log_path: Path.join(test_root, "access.log")
config :eirinchan, start_maintenance_worker: false
config :eirinchan, start_global_message_refresh_worker: false
config :eirinchan, start_access_log: false
config :eirinchan, start_health_log_worker: false
config :eirinchan, start_statistics_snapshots: false
config :eirinchan, media_processing_concurrency: 8
config :eirinchan, browser_presence_flush_interval_ms: false

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :eirinchan, EirinchanWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: String.duplicate("test-secret-key-base-", 4),
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

config :phoenix_live_view,
  # Enable helpful, but potentially expensive runtime checks
  enable_expensive_runtime_checks: true
