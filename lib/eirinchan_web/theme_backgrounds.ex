defmodule EirinchanWeb.ThemeBackgrounds do
  @moduledoc false

  # Index the bundled themes at build time. Use the actual stylesheet, since
  # installed themes and aliases can override registry entries with the same name.
  @glob Path.expand("../../priv/static/stylesheets/*.css", __DIR__)
  @files Path.wildcard(@glob)
  def __mix_recompile__?, do: Path.wildcard(@glob) != @files

  for file <- @files do
    @external_resource file
    css = File.read!(file) |> String.replace(~r{/\*.*?\*/}s, "")

    # Only the canvas and its decorative layers, never post icons or controls.
    # Later rules can replace earlier backgrounds (e.g. Lei Heng).
    property = ~r/(?:^|;)\s*(?:background(?:-image)?|content(?=\s*:\s*url\())\s*:\s*([^;]+)/i

    images =
      ~r/(?:^|[;{}])\s*((?:html|body|:root)(?:\s*,\s*body)?(?:::?(?:before|after))?)\s*\{([^{}]*)/i
      |> Regex.scan(css, capture: :all_but_first)
      |> Enum.flat_map(fn [selector, rules] ->
        for [value] <- Regex.scan(property, rules, capture: :all_but_first),
            target <- String.split(selector, ","),
            do: {String.trim(target), value}
      end)
      |> Map.new()
      |> Map.values()
      |> Enum.flat_map(fn value ->
        Regex.scan(~r{url\(\s*['"]?((?:/(?!/)|https://)[^'")\s]+)}i, value,
          capture: :all_but_first
        )
      end)
      |> List.flatten()
      |> Enum.uniq()

    if images != [] do
      def images(unquote("/stylesheets/" <> Path.basename(file))), do: unquote(images)
    end
  end

  def images(_), do: []
end
