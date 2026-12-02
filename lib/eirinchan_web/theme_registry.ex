defmodule EirinchanWeb.ThemeRegistry do
  @moduledoc false

  alias Eirinchan.Settings

  @internal_stylesheets MapSet.new([
                          "style.css",
                          "contrast.css",
                          "feedback.css",
                          "ipaccessauth.css",
                          "search.css",
                          "bluearchive.css",
                          "leiheng.css",
                          "eirinchan-public.css",
                          "eirinchan-mod.css"
                        ])
  @hidden_public_names MapSet.new(["contrast", "feedback", "ipaccessauth"])
  @preferred_public_order [
    "default",
    "vichan",
    "bluearchive",
    "spooky_suwako",
    "nazrin_grey",
    "reimu_red",
    "marisa_black",
    "leiheng",
    "christmas",
    "cirno",
    "hacker",
    "aya",
    "futabamonkey",
    "tomorrow",
    "shadow",
    "eientei1"
  ]

  @themes %{
    "default" => %{label: "Yotsuba", stylesheet: "/stylesheets/yotsuba.css"},
    "yotsuba" => %{label: "Yotsuba", stylesheet: "/stylesheets/yotsuba.css"},
    "vichan" => %{label: "Yotsuba B", stylesheet: "/stylesheets/style.css"},
    "bluearchive" => %{
      label: "Blue Archive",
      stylesheet: "/stylesheets/bluearchive.css",
      preload_assets: [
        "/stylesheets/assets/background_kivotos.jpg",
        "/stylesheets/assets/yuuka.png"
      ]
    },
    "spooky_suwako" => %{
      label: "Spooky Suwako",
      stylesheet: "/stylesheets/spooky_suwako.css"
    },
    "nazrin_grey" => %{
      label: "Nazrin Grey",
      stylesheet: "/stylesheets/nazrin_grey.css"
    },
    "reimu_red" => %{label: "Reimu Red", stylesheet: "/stylesheets/reimu_red.css"},
    "marisa_black" => %{label: "Marisa Black", stylesheet: "/stylesheets/marisa_black.css"},
    "leiheng" => %{
      label: "Lei Heng",
      stylesheet: "/stylesheets/leiheng.css",
      preload_assets: [
        "/stylesheets/assets/background_tiekan.jpg",
        "/stylesheets/assets/lei_heng.png"
      ]
    },
    "contrast" => %{label: "Contrast", stylesheet: "/stylesheets/contrast.css"},
    "feedback" => %{label: "Feedback", stylesheet: "/stylesheets/feedback.css"},
    "ipaccessauth" => %{label: "IpAccessAuth", stylesheet: "/auth/yotsuba.css"},
    "aya" => %{label: "Aya", stylesheet: "/stylesheets/aya.css"},
    "cirno" => %{label: "Cirno Blue", stylesheet: "/stylesheets/cirno.css"},
    "christmas" => %{
      label: "Christmas",
      stylesheet: "/stylesheets/christmas.css",
      preload_assets: [
        "/stylesheets/assets/background_christmas.jpg",
        "/stylesheets/assets/christmas_alice.png"
      ]
    },
    "eientei1" => %{
      label: "Eientei1",
      stylesheet: "/stylesheets/eientei1.css",
      preload_assets: ["/stylesheets/assets/eientei_night.jpg"]
    },
    "futabamonkey" => %{label: "Futaba Monkey", stylesheet: "/stylesheets/futabamonkey.css"},
    "hacker" => %{
      label: "Hacker",
      stylesheet: "/stylesheets/hacker.css",
      preload_assets: ["/stylesheets/assets/hacker_bg.jpg", "/stylesheets/assets/hacker1.jpg"]
    },
    "shadow" => %{label: "Westopolis", stylesheet: "/stylesheets/shadow.css"},
    "tomorrow" => %{label: "Tomorrow", stylesheet: "/stylesheets/tomorrow.css"}
  }

  def all, do: theme_entries(themes())

  def snapshot do
    themes = themes()
    default = default_theme()
    %{themes: themes, default: default, public: public_entries(themes, default)}
  end

  def public_all do
    public_entries(themes(), default_theme())
  end

  def public_default do
    %{default: default, public: options} = snapshot()
    public_lookup(default, options) || List.first(options)
  end

  def default_theme do
    case Settings.default_theme() do
      value when is_binary(value) and value != "" -> value
      _ -> "default"
    end
  end

  def fetch(name) when is_binary(name), do: fetch(name, themes())
  def fetch(_name), do: nil

  def fetch(name, themes) when is_binary(name), do: Map.get(themes, String.trim(name))
  def fetch(_name, _themes), do: nil

  def valid_theme?(name), do: not is_nil(fetch(name))

  def preload_assets(name), do: name |> fetch() |> theme_preload_assets()
  def preload_assets(name, themes), do: name |> fetch(themes) |> theme_preload_assets()

  defp theme_preload_assets(%{preload_assets: assets}) when is_list(assets), do: assets
  defp theme_preload_assets(_theme), do: []

  def public_lookup(identifier) when is_binary(identifier),
    do: public_lookup(identifier, public_all())

  def public_lookup(_identifier), do: nil

  def public_lookup(identifier, options) when is_binary(identifier) do
    value = String.trim(identifier)
    Enum.find(options, fn option -> option.name == value or option.label == value end)
  end

  def public_lookup(_identifier, _options), do: nil

  defp theme_entries(themes) do
    themes
    |> Enum.map(fn {name, theme} -> Map.put(theme, :name, name) end)
    |> Enum.sort_by(& &1.name)
  end

  defp public_entries(themes, default) do
    names =
      case configured_public_themes(themes) do
        [] -> detected_public_theme_names(themes)
        names -> names
      end

    (names ++ [default])
    |> Enum.uniq()
    |> Enum.reject(&MapSet.member?(@hidden_public_names, &1))
    |> Enum.flat_map(fn name ->
      case Map.fetch(themes, name) do
        {:ok, theme} -> [Map.put(theme, :name, name)]
        :error -> []
      end
    end)
    |> Enum.uniq_by(& &1.label)
  end

  defp themes do
    installed =
      Settings.installed_themes()
      |> Map.new(fn %{name: name, label: label, stylesheet: stylesheet} ->
        {name, %{label: label, stylesheet: stylesheet}}
      end)

    @themes
    |> Map.merge(detected_static_themes())
    |> Map.merge(installed)
  end

  defp detected_static_themes do
    static_stylesheet_dir()
    |> File.ls!()
    |> Enum.filter(&String.ends_with?(&1, ".css"))
    |> Enum.reject(&MapSet.member?(@internal_stylesheets, &1))
    |> Map.new(fn filename ->
      name = Path.rootname(filename)
      {name, %{label: theme_label(name), stylesheet: "/stylesheets/#{filename}"}}
    end)
  end

  defp static_stylesheet_dir do
    Application.app_dir(:eirinchan, "priv/static/stylesheets")
  end

  defp configured_public_themes(themes) do
    config = Settings.current_instance_config()

    from_public_list =
      case get_in(config, [:themes, :public]) || get_in(config, ["themes", "public"]) do
        names when is_list(names) ->
          names
          |> Enum.map(&to_string/1)
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))

        _ ->
          []
      end

    case from_public_list do
      [] -> configured_stylesheet_themes(config, themes)
      names -> names
    end
  end

  defp configured_stylesheet_themes(config, themes) do
    case Map.get(config, :stylesheets) || Map.get(config, "stylesheets") do
      stylesheets when is_map(stylesheets) ->
        entries = theme_entries(themes)

        stylesheets
        |> Enum.map(fn {label, stylesheet} ->
          theme_name_for_configured_stylesheet(entries, to_string(label), to_string(stylesheet))
        end)
        |> Enum.reject(&is_nil/1)

      _ ->
        []
    end
  end

  defp detected_public_theme_names(themes) do
    names = Map.keys(themes)

    preferred = Enum.filter(@preferred_public_order, &(&1 in names))
    remainder = names -- preferred

    preferred ++ Enum.sort(remainder)
  end

  defp theme_name_for_configured_stylesheet(entries, label, stylesheet) do
    stylesheet_path =
      case stylesheet do
        value ->
          if String.starts_with?(value, "/") do
            value
          else
            "/stylesheets/" <> Path.basename(value)
          end
      end

    entries
    |> Enum.find(fn theme ->
      theme.label == label or theme.stylesheet == stylesheet_path
    end)
    |> case do
      nil -> nil
      theme -> theme.name
    end
  end

  defp theme_label(name) do
    name
    |> String.replace(~r/[_+-]+/, " ")
    |> String.split()
    |> Enum.map_join(" ", &String.capitalize/1)
  end
end
