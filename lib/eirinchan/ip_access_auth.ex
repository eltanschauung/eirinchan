defmodule Eirinchan.IpAccessAuth do
  @moduledoc false

  alias Eirinchan.AccessSession
  alias Eirinchan.IpMatching

  @config_keys %{
    "auth_path" => :auth_path,
    "global_max_attempts" => :global_max_attempts,
    "grant_ttl_hours" => :grant_ttl_hours,
    "lockout_seconds" => :lockout_seconds,
    "max_attempts" => :max_attempts,
    "message" => :message,
    "passwords" => :passwords,
    "title" => :title,
    "window_seconds" => :window_seconds
  }

  @type config :: %{
          optional(:auth_path) => binary(),
          optional(:passwords) => binary() | [binary()],
          optional(:message) => binary(),
          optional(:title) => binary()
        }

  def default_config do
    Map.put(Eirinchan.Runtime.Config.default_config().ip_access_auth, :passwords, [])
  end

  def effective_config(config \\ %{}) do
    config
    |> Map.new(fn {key, value} -> {normalize_key(key), value} end)
    |> Map.take(Map.values(@config_keys))
    |> then(&Map.merge(default_config(), &1))
    |> Map.update!(:auth_path, &normalize_auth_path/1)
    |> Map.update!(:passwords, &normalized_passwords/1)
    |> Map.update!(:message, &normalize_message/1)
    |> Map.update!(:title, &normalize_title/1)
    |> Map.update!(:global_max_attempts, &positive_integer(&1, 100))
    |> Map.update!(:grant_ttl_hours, &positive_integer(&1, 168))
    |> Map.update!(:lockout_seconds, &positive_integer(&1, 900))
    |> Map.update!(:max_attempts, &positive_integer(&1, 5))
    |> Map.update!(:window_seconds, &positive_integer(&1, 300))
  end

  def auth_path(config \\ %{}) do
    normalize_auth_path(Map.get(config, :auth_path) || Map.get(config, "auth_path") || "/auth")
  end

  def configured_for_path?(request_path, config \\ %{}) when is_binary(request_path) do
    request_path == auth_path(config)
  end

  def authorize(ip, password, config \\ %{}, opts \\ [])

  def authorize(ip, password, config, opts) when is_binary(password) do
    passwords = effective_config(config).passwords

    normalized_password =
      if byte_size(password) <= 1024 and String.valid?(password),
        do: password |> String.trim() |> String.downcase(),
        else: ""

    cond do
      normalized_password == "" ->
        {:error, :password_required}

      passwords == [] ->
        {:error, :invalid_password}

      not Enum.any?(
        passwords,
        &(byte_size(normalized_password) == byte_size(&1) and
              Plug.Crypto.secure_compare(normalized_password, &1))
      ) ->
        {:error, :invalid_password}

      true ->
        AccessSession.issue(ip, String.trim(password), opts)
    end
  end

  def authorize(_, _, _, _), do: {:error, :password_required}

  # Subnets are still used for moderation and throttle buckets, never new grants.
  def subnet_for_ip(ip) do
    with {:ok, parsed} <- IpMatching.parse_ip(ip) do
      case parsed do
        {a, b, c, _d} ->
          {:ok, "#{a}.#{b}.#{c}.0/24"}

        {a, b, c, _d, _e, _f, _g, _h} ->
          {:ok,
           "#{Integer.to_string(a, 16)}:#{Integer.to_string(b, 16)}:#{Integer.to_string(c, 16)}::/48"
           |> String.downcase()}
      end
    else
      _ -> {:error, :invalid_ip}
    end
  end

  defp normalize_key(key) when is_atom(key), do: key

  defp normalize_key(key) when is_binary(key) do
    key
    |> String.trim()
    |> String.replace("-", "_")
    |> then(&Map.get(@config_keys, &1, &1))
  end

  defp normalize_key(key), do: key

  defp normalize_auth_path(path) do
    path =
      path
      |> to_string()
      |> String.trim()
      |> String.replace("\\", "/")

    if path == "" or path == "/" do
      "/auth"
    else
      cleaned = "/" <> String.trim(path, "/")

      if String.contains?(cleaned, "..") or not Regex.match?(~r|\A/[a-zA-Z0-9_./-]+\z|, cleaned) do
        "/auth"
      else
        cleaned
      end
    end
  end

  defp normalize_message(value) do
    value
    |> to_string()
    |> String.trim()
    |> case do
      "" -> default_config().message
      message -> message
    end
  end

  defp normalize_title(value) do
    value
    |> to_string()
    |> String.trim()
    |> case do
      "" -> default_config().title
      title -> title
    end
  end

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value

  defp positive_integer(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> default
    end
  end

  defp positive_integer(_value, default), do: default

  defp normalized_passwords(value) when is_list(value) do
    value
    |> Enum.map(&to_string/1)
    |> Enum.join(",")
    |> normalized_passwords()
  end

  defp normalized_passwords(value) do
    value
    |> to_string()
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reject(&String.starts_with?(&1, "hmac-sha256:v1:"))
    |> Enum.map(&String.downcase/1)
    |> Enum.uniq()
  end
end
