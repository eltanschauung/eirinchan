defmodule EirinchanWeb.ThemeControllerTest do
  use EirinchanWeb.ConnCase, async: false

  setup do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-theme-controller-#{System.unique_integer([:positive])}.json"
      )

    File.rm(path)
    Application.put_env(:eirinchan, :instance_config_path, path)
    :ok = Eirinchan.Settings.persist_instance_config(%{})

    on_exit(fn ->
      Application.put_env(:eirinchan, :instance_config_path, original_path)
      File.rm(path)
    end)

    :ok
  end

  test "theme update stores the selected theme cookie and redirects back", %{conn: conn} do
    conn =
      post(conn, "/theme", %{
        "_csrf_token" => Plug.CSRFProtection.get_csrf_token(),
        "theme" => "vichan",
        "return_to" => "/search"
      })

    assert redirected_to(conn) == "/search"
    assert conn.resp_cookies["theme"].value == "vichan"
    assert conn.resp_cookies["theme"].path == "/"
    refute conn.resp_cookies["theme"].http_only
    refute conn.resp_cookies["theme"].secure
    assert conn.resp_cookies["theme"].same_site == "Lax"
  end

  test "requests pick up installed theme changes in the configured stylesheet list", %{conn: conn} do
    alias Eirinchan.Settings

    :ok = Settings.persist_instance_config(%{stylesheets: %{"Custom Theme" => "custom.css"}})

    theme = %{name: "custom", label: "Custom Theme", stylesheet: "/stylesheets/custom.css"}
    assert {:ok, _theme} = Settings.upsert_theme(theme)

    conn = put_req_cookie(conn, "theme", "Custom Theme")
    before_update = get(conn, "/")
    assert before_update.status == 200
    assert before_update.assigns.theme_name == "custom"
    assert before_update.assigns.theme_stylesheet == theme.stylesheet
    assert Enum.find(before_update.assigns.theme_options, &(&1.name == "custom")) == theme

    updated_theme = %{theme | stylesheet: "/stylesheets/custom-v2.css"}
    assert {:ok, _theme} = Settings.upsert_theme(updated_theme)

    after_update = get(conn, "/")
    assert after_update.status == 200
    assert after_update.assigns.theme_stylesheet == updated_theme.stylesheet
    assert Enum.find(after_update.assigns.theme_options, &(&1.name == "custom")) == updated_theme
  end

  test "theme update uses the configured preference cookie lifetime", %{conn: conn} do
    :ok = Eirinchan.Settings.persist_instance_config(%{preference_cookie_max_age_seconds: 12_345})

    conn =
      post(conn, "/theme", %{
        "_csrf_token" => Plug.CSRFProtection.get_csrf_token(),
        "theme" => "vichan",
        "return_to" => "/search"
      })

    assert conn.resp_cookies["theme"].max_age == 12_345
  end

  test "theme update falls back to the default theme for invalid values", %{conn: conn} do
    conn =
      post(conn, "/theme", %{
        "_csrf_token" => Plug.CSRFProtection.get_csrf_token(),
        "theme" => "not-a-theme",
        "return_to" => "https://example.test/elsewhere"
      })

    assert redirected_to(conn) == "/"
    assert conn.resp_cookies["theme"].value == "default"
  end

  test "theme update rejects scheme-relative and header-injection return paths", %{conn: conn} do
    for return_to <- ["//example.test/elsewhere", "/safe\r\nlocation: https://example.test"] do
      response =
        post(conn, "/theme", %{
          "_csrf_token" => Plug.CSRFProtection.get_csrf_token(),
          "theme" => "vichan",
          "return_to" => return_to
        })

      assert redirected_to(response) == "/"
    end
  end

  test "theme update stores board-scoped theme selections when board is provided", %{conn: conn} do
    conn =
      post(conn, "/theme", %{
        "_csrf_token" => Plug.CSRFProtection.get_csrf_token(),
        "theme" => "vichan",
        "board" => "qa",
        "return_to" => "/qa"
      })

    assert redirected_to(conn) == "/qa"
    assert conn.resp_cookies["board_themes"].value == ~s({"qa":"vichan"})
    refute Map.has_key?(conn.resp_cookies, "theme")
  end

  test "theme update does not write cookies for a board with a forced theme", %{conn: conn} do
    board_fixture(%{
      uri: "forcedthemeboard",
      title: "Forced Theme Board",
      config_overrides: %{force_theme: "bluearchive"}
    })

    conn =
      post(conn, "/theme", %{
        "_csrf_token" => Plug.CSRFProtection.get_csrf_token(),
        "theme" => "tomorrow",
        "board" => "forcedthemeboard",
        "return_to" => "/forcedthemeboard/"
      })

    assert redirected_to(conn) == "/forcedthemeboard/"
    refute Map.has_key?(conn.resp_cookies, "board_themes")
    refute Map.has_key?(conn.resp_cookies, "theme")
  end
end
