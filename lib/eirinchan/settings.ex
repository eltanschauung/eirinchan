defmodule Eirinchan.Settings do
  @moduledoc """
  Persists instance-level runtime overrides for the browser admin config editor.
  """

  alias Eirinchan.Runtime.Config
  alias Eirinchan.SecureFile

  @spec current_instance_config() :: map()
  def current_instance_config, do: cached(:overrides)

  @doc "Returns instance settings merged with defaults and normalized runtime bounds."
  @spec effective_instance_config() :: map()
  def effective_instance_config, do: cached(:effective)

  @spec raw_instance_config_json() :: binary() | nil
  def raw_instance_config_json, do: cached(:raw)

  # Use one snapshot for the editor and runtime. Serialize cold fills with
  # writers so a late reader cannot republish a stale revision after a save.
  defp cached(field) do
    key = {__MODULE__, config_path()}

    case :persistent_term.get(key, %{}) do
      %{^field => value} ->
        value

      _ ->
        exclusive(fn ->
          snapshot = :persistent_term.get(key, nil) || load_snapshot()

          snapshot =
            Map.put_new_lazy(snapshot, field, fn -> Config.compose(nil, snapshot.overrides) end)

          :persistent_term.put(key, snapshot)
          Map.fetch!(snapshot, field)
        end)
    end
  end

  @spec installed_themes() :: [map()]
  def installed_themes, do: installed_themes(current_instance_config())

  defp installed_themes(config) do
    config
    |> Map.get(:themes, %{})
    |> Map.get(:installed, [])
    |> Enum.map(&normalize_theme_definition/1)
    |> Enum.reject(&is_nil/1)
  end

  @spec default_theme() :: binary() | nil
  def default_theme, do: default_theme(current_instance_config())

  defp default_theme(config) do
    config
    |> Map.get(:themes, %{})
    |> Map.get(:default)
    |> case do
      value when is_binary(value) -> String.trim(value)
      _ -> nil
    end
  end

  @spec persisted_instance_config() :: map() | nil
  def persisted_instance_config do
    current_instance_config()
  end

  def refresh_instance_config_cache do
    exclusive(&invalidate_cache/0)
  end

  defp invalidate_cache do
    :persistent_term.erase({__MODULE__, config_path()})

    if Process.whereis(EirinchanWeb.FragmentCache) do
      EirinchanWeb.FragmentCache.clear()
    end

    :ok
  end

  @empty_snapshot %{raw: nil, overrides: %{}}

  defp load_snapshot do
    case read_snapshot() do
      {:ok, snapshot} -> snapshot
      {:error, _} -> @empty_snapshot
    end
  end

  # Only an absent file can be treated as an empty document by writers.
  defp read_snapshot do
    path = config_path()

    with true <- is_binary(path),
         {:ok, body} <- File.read(path),
         {:ok, decoded} when is_map(decoded) <- Jason.decode(body) do
      {:ok, %{raw: body, overrides: Config.normalize_override_keys(decoded)}}
    else
      {:error, :enoent} -> {:ok, @empty_snapshot}
      _ -> {:error, :invalid_json}
    end
  end

  def revision(json), do: :crypto.hash(:sha256, json || "{}") |> Base.url_encode64()

  defp exclusive(fun) do
    :global.trans({{__MODULE__, config_path()}, self()}, fun, [node()])
  end

  def patch(changes) when is_map(changes) do
    modify(fn current -> {:ok, Map.merge(current, changes), :ok} end)
  end

  @doc "Apply a read-modify-write operation to the latest settings under the writer lock."
  def modify(fun) when is_function(fun, 1) do
    exclusive(fn ->
      with {:ok, current} <- read_snapshot(),
           {:ok, next, result} <- fun.(current.overrides),
           :ok <- write_config(next, current) do
        result
      end
    end)
  end

  def update_instance_config_from_json(raw_json, expected \\ nil) when is_binary(raw_json) do
    with {:ok, decoded} when is_map(decoded) <- Jason.decode(raw_json),
         normalized = Config.normalize_override_keys(decoded),
         :ok <- Eirinchan.Antispam.Filter.validate(normalized) do
      exclusive(fn ->
        with {:ok, current} <- read_snapshot(),
             :ok <- check_revision(current, expected),
             :ok <- write_config(normalized, current, decoded, raw_json) do
          {:ok, normalized}
        end
      end)
    else
      {:error, :invalid_filter} = error -> error
      _ -> {:error, :invalid_json}
    end
  end

  defp check_revision(_current, nil), do: :ok

  defp check_revision(current, expected) do
    if expected == revision(current.raw || encode_for_edit(%{})), do: :ok, else: {:error, :stale}
  end

  @spec persist_instance_config(map()) :: :ok | {:error, term()}
  def persist_instance_config(overrides) when is_map(overrides) do
    modify(fn _current -> {:ok, overrides, :ok} end)
  end

  def persist_instance_config_raw_json(raw_json, expected \\ nil) when is_binary(raw_json) do
    with {:ok, _} <- update_instance_config_from_json(raw_json, expected), do: :ok
  end

  defp write_config(overrides, current, decoded \\ nil, raw_json \\ nil) do
    processed =
      overrides
      |> preserve_hidden_instance_state(current.overrides)
      |> stringify_keys()

    # Preserve the author's formatting when normalization changed nothing.
    contents =
      if processed == decoded,
        do: raw_json,
        else: Jason.encode_to_iodata!(processed, pretty: true)

    with :ok <- SecureFile.atomic_write(config_path(), contents), do: invalidate_cache()
  end

  @spec config_path() :: binary() | nil
  def config_path do
    Application.get_env(:eirinchan, :instance_config_path)
  end

  @spec encode_for_edit(map()) :: binary()
  def encode_for_edit(overrides) when is_map(overrides) do
    overrides
    |> stringify_keys()
    |> Jason.encode!(pretty: true)
  end

  defp stringify_keys(value) when is_map(value) do
    Map.new(value, fn {key, nested_value} ->
      {to_string(key), stringify_keys(nested_value)}
    end)
  end

  defp stringify_keys(value) when is_list(value), do: Enum.map(value, &stringify_keys/1)
  defp stringify_keys(value), do: value

  @spec upsert_theme(map()) :: {:ok, map()} | {:error, :invalid_theme}
  def upsert_theme(attrs) when is_map(attrs) do
    case normalize_theme_definition(attrs) do
      nil ->
        {:error, :invalid_theme}

      theme ->
        modify(fn config ->
          updated =
            installed_themes(config)
            |> Enum.reject(&(&1.name == theme.name))
            |> then(&[theme | &1])
            |> Enum.sort_by(& &1.name)

          save_themes(config, updated, default_theme(config), {:ok, theme})
        end)
    end
  end

  @spec delete_theme(binary()) :: :ok | {:error, :not_found}
  def delete_theme(name) when is_binary(name) do
    name = String.trim(name)

    modify(fn config ->
      themes = installed_themes(config)
      updated = Enum.reject(themes, &(&1.name == name))

      if updated == themes do
        {:error, :not_found}
      else
        default = default_theme(config)
        save_themes(config, updated, if(default != name, do: default), :ok)
      end
    end)
  end

  @spec set_default_theme(binary()) :: :ok | {:error, :invalid_theme}
  def set_default_theme(name) when is_binary(name) do
    case String.trim(name) do
      "" ->
        {:error, :invalid_theme}

      name ->
        modify(fn config ->
          save_themes(config, get_in(config, [:themes, :installed]) || [], name, :ok)
        end)
    end
  end

  defp save_themes(config, installed, default, result) do
    next = put_themes_config(config, %{default: default, installed: installed})
    {:ok, bump_asset_version(next), result}
  end

  @spec current_asset_version() :: binary() | nil
  def current_asset_version do
    case current_instance_config() |> Map.get(:asset_version) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp normalize_theme_definition(attrs) when is_map(attrs) do
    name =
      attrs[:name] ||
        attrs["name"]
        |> to_string()
        |> String.trim()

    label =
      attrs[:label] ||
        attrs["label"]
        |> to_string()
        |> String.trim()

    stylesheet =
      attrs[:stylesheet] ||
        attrs["stylesheet"]
        |> to_string()
        |> String.trim()

    if name == "" or label == "" or stylesheet == "" do
      nil
    else
      %{name: name, label: label, stylesheet: stylesheet}
    end
  rescue
    _ -> nil
  end

  defp normalize_theme_definition(_attrs), do: nil

  defp preserve_hidden_instance_state(overrides, current) do
    overrides
    |> maybe_preserve_key(current, :template_themes)
    |> maybe_preserve_nested_key(current, :themes, :page_enabled)
  end

  defp maybe_preserve_key(overrides, current, key) do
    if Map.has_key?(overrides, key) or not Map.has_key?(current, key) do
      overrides
    else
      Map.put(overrides, key, Map.get(current, key))
    end
  end

  defp maybe_preserve_nested_key(overrides, current, parent, child) do
    current_parent = Map.get(current, parent)
    override_parent = Map.get(overrides, parent)

    cond do
      not is_map(current_parent) ->
        overrides

      is_map(override_parent) and Map.has_key?(override_parent, child) ->
        overrides

      not Map.has_key?(current_parent, child) ->
        overrides

      true ->
        Map.put(
          overrides,
          parent,
          Map.put(override_parent || %{}, child, Map.get(current_parent, child))
        )
    end
  end

  defp put_themes_config(config, updates) do
    Map.put(config, :themes, Map.merge(Map.get(config, :themes, %{}), updates))
  end

  defp bump_asset_version(config) do
    Map.put(config, :asset_version, Integer.to_string(System.system_time(:millisecond)))
  end
end
