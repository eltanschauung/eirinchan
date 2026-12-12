defmodule Eirinchan.MixProject do
  use Mix.Project

  def project do
    [
      app: :eirinchan,
      version: File.read!(Path.join(__DIR__, "VERSION")) |> String.trim(),
      elixir: "~> 1.20.4",
      elixirc_paths: elixirc_paths(Mix.env()),
      start_permanent: Mix.env() == :prod,
      aliases: aliases(),
      deps: deps()
    ]
  end

  # Configuration for the OTP application.
  #
  # Type `mix help compile.app` for more information.
  def application do
    [
      mod: {Eirinchan.Application, []},
      extra_applications: [:logger, :runtime_tools, :crypto, :public_key, :inets, :locus]
    ]
  end

  # Specifies which paths to compile per environment.
  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_), do: ["lib"]

  # Specifies your project dependencies.
  #
  # Type `mix help deps` for examples and options.
  defp deps do
    [
      {:phoenix, "~> 1.8.16"},
      {:plug, "~> 1.20.3"},
      {:phoenix_ecto, "~> 4.7.0"},
      {:ecto_sql, "~> 3.14"},
      {:postgrex, "~> 0.22.4"},
      {:phoenix_html, "~> 4.0"},
      {:phoenix_live_reload, "~> 1.2", only: :dev},
      {:phoenix_live_view, "~> 1.2.13"},
      {:floki, "~> 0.38.4"},
      {:telemetry_metrics, "~> 1.0"},
      {:telemetry_poller, "~> 1.0"},
      {:jason, "~> 1.2"},
      {:locus, "~> 2.3.17"},
      {:dns_cluster, "~> 0.3.1"},
      {:bandit, "~> 1.14.1"},
      {:argon2_elixir, "~> 4.1"}
    ]
  end

  # Aliases are shortcuts or tasks specific to the current project.
  # For example, to install project dependencies and perform other setup tasks, run:
  #
  #     $ mix setup
  #
  # See the documentation for `Mix` for more info on aliases.
  defp aliases do
    [
      setup: ["deps.get", "ecto.setup"],
      "ecto.setup": ["ecto.create", "ecto.migrate", "run priv/repo/seeds.exs"],
      "ecto.reset": ["ecto.drop", "ecto.setup"],
      "assets.setup": ["cmd npm ci --ignore-scripts --no-audit --no-fund"],
      "assets.build": [
        "assets.setup",
        "run --no-start priv/scripts/build_public_bundles.exs",
        "cmd npm run js:audit",
        "cmd npm test"
      ],
      "assets.audit": ["assets.setup", "cmd npm run js:audit", "cmd npm test"],
      test: ["ecto.create --quiet", "ecto.migrate --quiet", "test"]
    ]
  end
end
