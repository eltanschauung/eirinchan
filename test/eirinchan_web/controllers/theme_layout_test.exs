defmodule EirinchanWeb.ThemeLayoutTest do
  use EirinchanWeb.ConnCase, async: false

  setup do
    original_path = Application.get_env(:eirinchan, :instance_config_path)

    path =
      Path.join(
        System.tmp_dir!(),
        "eirinchan-theme-layout-#{System.unique_integer([:positive])}.json"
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

  test "backgrounds are requested before CSS with the exact CSS URLs", %{conn: conn} do
    for path <- ["/search.php?q=", "/auth"] do
      page = conn |> put_req_cookie("theme", "christmas") |> get(path) |> html_response(200)
      [head | _] = String.split(page, ~s(rel="stylesheet"), parts: 2)
      assert head =~ ~s(fetchpriority="high")
      assert head =~ ~s(href="/stylesheets/assets/background_christmas.jpg")
      assert head =~ ~s(href="/stylesheets/assets/christmas_alice.png")
      refute page =~ "background_christmas.jpg?"
    end
  end

  test "preloads follow the active media query" do
    assigns = %{
      primary_stylesheet: "/stylesheets/christmas.css",
      auto_theme_light: %{stylesheet: "/stylesheets/aya.css"},
      auto_theme_dark: %{stylesheet: "/stylesheets/christmas.css"}
    }

    images = EirinchanWeb.Layouts.background_images(assigns)

    assert {"/stylesheets/assets/background_christmas.jpg", "(prefers-color-scheme: dark)"} in images

    assert {"/stylesheets/assets/backgroundaya.png", "(prefers-color-scheme: light)"} in images
  end

  test "selected theme stylesheet is rendered into the root layout", %{conn: conn} do
    page =
      conn
      |> put_req_cookie("theme", "tomorrow")
      |> get("/search.php", %{"q" => ""})
      |> html_response(200)

    refute page =~ ~s(action="/theme")
    assert page =~ ~s(/stylesheets/style.css)
    assert page =~ "Tomorrow"
    assert page =~ "Blue Archive"
    assert page =~ "Spooky Suwako"
    assert page =~ "Nazrin Grey"
    assert page =~ "Reimu Red"
    assert page =~ "Marisa Black"
    assert page =~ "Christmas"
    assert page =~ "Eientei1"
    assert page =~ "Yotsuba B"
    assert page =~ "Yotsuba"
    assert page =~ "/stylesheets/tomorrow.css"
    assert page =~ "/stylesheets/bluearchive.css"
    assert page =~ "/stylesheets/spooky_suwako.css"
    assert page =~ "/stylesheets/nazrin_grey.css"
    assert page =~ "/stylesheets/reimu_red.css"
    assert page =~ "/stylesheets/marisa_black.css"
    assert page =~ "/stylesheets/christmas.css"
    assert page =~ "/stylesheets/eientei1.css"
    assert page =~ "/stylesheets/yotsuba.css"
    refute page =~ "Keyed Frog"

    labels =
      Regex.scan(~r/<option[^>]*>([^<]+)<\/option>/, page, capture: :all_but_first)
      |> List.flatten()

    blue_archive_index = Enum.find_index(labels, &(&1 == "Blue Archive"))

    assert Enum.slice(labels, blue_archive_index + 1, 4) == [
             "Spooky Suwako",
             "Nazrin Grey",
             "Reimu Red",
             "Marisa Black"
           ]
  end

  test "Device Style comes first and follows the device after a fixed global selection", %{conn: conn} do
    page =
      conn
      |> put_req_cookie("theme", "device")
      |> put_req_cookie("eirinchan_color_scheme", "dark")
      |> get("/search.php", %{"q" => ""})
      |> html_response(200)
      |> Floki.parse_document!()

    assert ["Device Style" | _] = Floki.attribute(page, "[data-style-select] option", "value")
    assert ["Device Style"] = Floki.attribute(page, "[data-style-select] option[selected]", "value")
    assert ["tomorrow"] = Floki.attribute(page, "#stylesheet", "data-auto-theme-dark-name")
  end

  test "matching seasonal themes are overridden only for explicit Device Style", %{conn: conn} do
    :ok = Eirinchan.Settings.persist_instance_config(%{
      default_theme: "christmas",
      default_theme_dark: "christmas"
    })

    page = conn |> get("/search.php?q=") |> html_response(200)
    assert page =~ ~s(data-auto-theme-light-name="christmas")
    assert page =~ ~s(data-auto-theme-dark-name="christmas")

    page = conn |> put_req_cookie("theme", "device") |> get("/search.php?q=") |> html_response(200)
    assert page =~ ~s(data-auto-theme-light-name="yotsuba")
    assert page =~ ~s(data-auto-theme-dark-name="tomorrow")
  end

  test "instance default dark theme is selected without a saved theme", %{conn: conn} do
    :ok = Eirinchan.Settings.persist_instance_config(%{default_theme_dark: "tomorrow"})

    page =
      conn
      |> put_req_cookie("eirinchan_color_scheme", "dark")
      |> get("/search.php", %{"q" => ""})
      |> html_response(200)

    assert page =~ ~s(id="stylesheet")
    assert page =~ ~s(href="/stylesheets/tomorrow.css)
  end
end
