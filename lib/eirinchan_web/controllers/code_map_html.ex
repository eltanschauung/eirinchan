defmodule EirinchanWeb.CodeMapHTML do
  use EirinchanWeb, :html

  @style_path Path.join(__DIR__, "code_map_html/map.css")
  @external_resource @style_path
  @css File.read!(@style_path)
  defp css, do: @css

  defp source(path), do: "https://github.com/eltanschauung/eirinchan/blob/main-release/" <> path

  embed_templates("code_map_html/*.html")
end
