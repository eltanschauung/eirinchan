defmodule EirinchanWeb.Layouts do
  @moduledoc """
  This module holds different layouts used by your application.

  See the `layouts` directory for all templates available.
  The "root" layout is a skeleton rendered as part of the
  application router. The "app" layout is set as the default
  layout on both `use EirinchanWeb, :controller` and
  `use EirinchanWeb, :live_view`.
  """
  use EirinchanWeb, :html

  embed_templates "layouts/*"

  @light_media "(prefers-color-scheme: light)"
  @dark_media "(prefers-color-scheme: dark)"
  @dark_stylesheets ~w(
    aya caffe christmas contrast dark dark_roach eientei1 ferus futaba-dark gentoochan greendark hacker
    luna marisa_black nigrachan northboard_cb piwnichan shadow spooky_suwako szalet terminal2
    testorange tomorrow
  )

  def background_images(assigns) do
    links = theme_links(assigns)
    primary = assigns[:primary_stylesheet] || assigns[:theme_stylesheet]

    for {sheet, media} <- [
          {primary, links[:primary_media]},
          {links[:alternate], links[:alternate_media]}
        ],
        url <- EirinchanWeb.ThemeBackgrounds.images(sheet),
        do: {url, media}
  end

  def loading_background_media(assigns) do
    stylesheet = assigns[:primary_stylesheet] || assigns[:theme_stylesheet]

    cond do
      automatic_theme?(assigns) -> @dark_media
      dark_stylesheet?(stylesheet) -> "all"
      true -> nil
    end
  end

  def theme_links(assigns) do
    if automatic_theme?(assigns) do
      theme_links(
        assigns.primary_stylesheet,
        assigns.auto_theme_light.stylesheet,
        assigns.auto_theme_dark.stylesheet
      )
    else
      %{}
    end
  end

  defp automatic_theme?(%{
         primary_stylesheet: primary,
         auto_theme_light: light,
         auto_theme_dark: dark
       })
       when is_binary(primary) and is_map(light) and is_map(dark),
       do: true

  defp automatic_theme?(_assigns), do: false

  defp theme_links(_primary, same, same), do: %{automatic?: true}

  defp theme_links(dark, light, dark) do
    %{
      automatic?: true,
      primary_media: @dark_media,
      alternate: light,
      alternate_media: @light_media
    }
  end

  defp theme_links(_primary, _light, dark) do
    %{
      automatic?: true,
      primary_media: @light_media,
      alternate: dark,
      alternate_media: @dark_media
    }
  end

  defp dark_stylesheet?("/stylesheets/" <> filename),
    do: Path.rootname(filename, ".css") in @dark_stylesheets

  defp dark_stylesheet?(_stylesheet), do: false

  def versioned_javascript(path, version) do
    case EirinchanWeb.JsBundles.asset_digest(path) do
      nil -> versioned_asset(path, version)
      digest when version in [nil, ""] -> versioned_asset(path, digest)
      digest -> versioned_asset(path, "#{version}-#{digest}")
    end
  end

  def versioned_asset(path, nil), do: path
  def versioned_asset(path, ""), do: path

  def versioned_asset(path, version) do
    separator = if String.contains?(path, "?"), do: "&", else: "?"
    "#{path}#{separator}v=#{URI.encode_www_form(to_string(version))}"
  end

  def default_website_description(description, extra_meta_tags) when is_binary(description) do
    page_has_description? =
      Enum.any?(List.wrap(extra_meta_tags), fn
        %{name: "description"} -> true
        %{"name" => "description"} -> true
        _entry -> false
      end)

    if page_has_description?, do: nil, else: description
  end

  def default_website_description(_description, _extra_meta_tags), do: nil
end
