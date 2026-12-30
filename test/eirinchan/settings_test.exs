defmodule Eirinchan.SettingsTest do
  use ExUnit.Case, async: false

  alias Eirinchan.Settings

  setup do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-settings-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)
    Settings.refresh_instance_config_cache()

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      Settings.refresh_instance_config_cache()
      File.rm(path)
    end)

    :ok
  end

  test "raw, normalized and effective reads share a revision until refresh" do
    path = Settings.config_path()
    first = ~s({"maxBody":123})
    File.write!(path, first)
    assert Settings.raw_instance_config_json() == first
    File.write!(path, ~s({"maxBody":456}))
    assert Settings.current_instance_config().max_body == 123
    assert Settings.effective_instance_config().max_body == 123

    assert {:error, :stale} =
             Settings.update_instance_config_from_json("{}", Settings.revision(first))

    Settings.refresh_instance_config_cache()
    assert Settings.effective_instance_config().max_body == 456
    assert Settings.current_instance_config().max_body == 456
    assert Settings.raw_instance_config_json() == ~s({"maxBody":456})
  end

  test "writes reject unreadable documents and malformed raw input without replacing settings" do
    path = Settings.config_path()
    assert {:error, :invalid_json} = Settings.persist_instance_config_raw_json("[]")
    assert {:error, :invalid_json} = Settings.persist_instance_config_raw_json("{")
    refute File.exists?(path)
    File.write!(path, "{")
    assert {:error, :invalid_json} = Settings.patch(%{max_body: 25})
    assert {:error, :invalid_json} = Settings.persist_instance_config(%{})
    assert {:error, :invalid_json} = Settings.update_instance_config_from_json("{}")
    assert File.read!(path) == "{"
  end

  test "current_instance_config is refreshed after persisting new config" do
    assert Settings.current_instance_config() == %{}

    assert :ok = Settings.persist_instance_config(%{anonymous: "Anon"})
    assert Settings.current_instance_config().anonymous == "Anon"

    assert :ok = Settings.persist_instance_config(%{anonymous: "Nameless"})
    assert Settings.current_instance_config().anonymous == "Nameless"
  end

  test "persisted settings are atomically replaced with owner-only permissions" do
    path = Application.fetch_env!(:eirinchan, :instance_config_path)
    File.write!(path, "{}")
    File.chmod!(path, 0o644)

    assert :ok = Settings.persist_instance_config(%{captcha: %{secret: "sensitive"}})
    assert File.stat!(path).mode |> Bitwise.band(0o777) == 0o600
    assert Jason.decode!(File.read!(path))["captcha"]["secret"] == "sensitive"
    assert Path.wildcard(Path.join(Path.dirname(path), ".#{Path.basename(path)}.*.tmp")) == []
  end

  test "IP access passwords are preserved exactly when settings are persisted" do
    encoded = Eirinchan.CredentialHash.hash("legacy", :ip_access)

    assert :ok =
             Settings.persist_instance_config(%{
               ip_access_passwords: [encoded, "Door", "other"]
             })

    stored = Settings.current_instance_config().ip_access_passwords
    assert stored == [encoded, "Door", "other"]
    assert File.read!(Application.fetch_env!(:eirinchan, :instance_config_path)) =~ "Door"
  end

  test "raw settings preserve authored JSON including mixed IP access password formats" do
    raw_json = "{\n  \"Flags\": \"/flags\",\n  \"Home\": \"/\"\n}\n"

    assert :ok = Settings.persist_instance_config_raw_json(raw_json)
    assert Settings.raw_instance_config_json() == raw_json

    encoded = Eirinchan.CredentialHash.hash("legacy", :ip_access)
    password_json = ~s({"ip_access_passwords":["#{encoded}","Door"],"anonymous":"Anon"})

    assert :ok = Settings.persist_instance_config_raw_json(password_json)
    assert File.read!(Application.fetch_env!(:eirinchan, :instance_config_path)) == password_json

    assert Settings.current_instance_config().ip_access_passwords == [encoded, "Door"]
  end

  test "persist_instance_config preserves page theme state when overrides omit it" do
    assert :ok =
             Settings.persist_instance_config(%{
               anonymous: "Anon",
               template_themes: %{installed: %{"catalog" => %{}}},
               themes: %{page_enabled: ["catalog"]}
             })

    assert :ok = Settings.persist_instance_config(%{anonymous: "Nameless"})

    config = Settings.current_instance_config()
    assert config.template_themes.installed[:catalog] == %{}
    assert config.themes.page_enabled == ["catalog"]
  end

  test "theme updates preserve existing theme metadata" do
    assert :ok =
             Settings.persist_instance_config(%{
               themes: %{public: ["christmas"], page_enabled: ["catalog"]}
             })

    assert :ok = Settings.set_default_theme("christmas")

    config = Settings.current_instance_config()
    assert config.themes.public == ["christmas"]
    assert config.themes.page_enabled == ["catalog"]
    assert config.themes.default == "christmas"
  end

  test "simultaneous additions to the same theme collection both survive" do
    tasks =
      for name <- ["one", "two"] do
        Task.async(fn ->
          Settings.upsert_theme(%{name: name, label: name, stylesheet: name <> ".css"})
        end)
      end

    for task <- tasks, do: assert({:ok, _} = Task.await(task))
    assert Enum.map(Settings.installed_themes(), & &1.name) == ["one", "two"]
  end

  test "independent patches merge and a stale full editor cannot erase a change" do
    :ok = Settings.patch(%{threads_per_page: 9})
    old = Settings.raw_instance_config_json()
    :ok = Settings.patch(%{threads_per_page: 10})
    :ok = Settings.patch(%{threads_preview: 3})

    assert {:error, :stale} =
             Settings.update_instance_config_from_json(old, Settings.revision(old))

    assert %{threads_per_page: 10, threads_preview: 3} = Settings.current_instance_config()
  end
end
