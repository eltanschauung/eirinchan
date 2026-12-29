defmodule Eirinchan.Captcha do
  @moduledoc false

  @providers %{
    "native" => "captcha",
    "recaptcha" => "g-recaptcha-response",
    "hcaptcha" => "h-captcha-response"
  }

  def applies?(%{dynamic: ip, provider: provider}, request)
      when is_binary(ip) and provider != "native",
      do: remote_ip_string(request[:remote_ip] || request["remote_ip"]) == ip

  def applies?(_, _), do: true

  def verify(config, params, request) do
    captcha = Map.get(config, :captcha, %{})
    provider = Map.get(captcha, :provider, "native")
    field = field(provider)
    response = params[field] |> to_string() |> String.trim()

    case provider do
      "native" ->
        if get_in(captcha, [:native, :provider_check]) do
          native_provider(captcha, params["captcha_text"] || response, params["captcha_cookie"])
        else
          verify_native(captcha, response)
        end

      "recaptcha" ->
        verify_remote(captcha, response, request)

      "hcaptcha" ->
        verify_remote(captcha, response, request)

      _ ->
        verify_native(captcha, response)
    end
  end

  def field(provider), do: Map.get(@providers, provider, "captcha")

  defp native_provider(captcha, text, cookie)
       when is_binary(cookie) and cookie != "" and text != "" do
    native = captcha.native
    endpoint = URI.merge(EirinchanWeb.Endpoint.url(), native.provider_check)
    query = URI.encode_query(%{mode: "check", text: text, cookie: cookie, extra: native.extra})
    url = URI.append_query(endpoint, query) |> URI.to_string() |> to_charlist()

    opts = [
      autoredirect: false,
      timeout: captcha.http_timeout_ms,
      connect_timeout: captcha.http_timeout_ms
    ]

    case :httpc.request(:get, {url, []}, opts, body_format: :binary) do
      {:ok, {{_, 200, _}, _, "1"}} -> :ok
      _ -> {:error, :invalid_captcha}
    end
  end

  defp native_provider(_, _, _), do: {:error, :invalid_captcha}

  defp verify_native(captcha, response) do
    expected = Map.get(captcha, :expected_response)

    if expected && response != "" && response == expected do
      :ok
    else
      {:error, :invalid_captcha}
    end
  end

  defp verify_remote(captcha, response, request) do
    cond do
      response == "" ->
        {:error, :invalid_captcha}

      is_binary(captcha[:verify_url]) and captcha[:verify_url] != "" ->
        remote_verify(captcha, response, request)

      true ->
        verify_native(captcha, response)
    end
  end

  defp remote_verify(captcha, response, request) do
    body =
      URI.encode_query(%{
        "secret" => to_string(captcha[:secret] || ""),
        "response" => response,
        "remoteip" => remote_ip_string(request[:remote_ip] || request["remote_ip"]) || ""
      })

    headers = [{~c"content-type", ~c"application/x-www-form-urlencoded"}]
    timeout = captcha[:http_timeout_ms] || 5_000

    case :httpc.request(
           :post,
           {to_charlist(captcha[:verify_url]), headers, ~c"application/x-www-form-urlencoded",
            body},
           [timeout: timeout, connect_timeout: timeout, autoredirect: false],
           body_format: :binary
         ) do
      {:ok, {{_, 200, _}, _headers, response_body}} ->
        parse_verify_response(response_body)

      _ ->
        {:error, :invalid_captcha}
    end
  end

  defp parse_verify_response(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"success" => true}} -> :ok
      {:ok, %{success: true}} -> :ok
      _ -> {:error, :invalid_captcha}
    end
  rescue
    _ -> {:error, :invalid_captcha}
  end

  defp remote_ip_string({a, b, c, d}), do: Enum.join([a, b, c, d], ".")

  defp remote_ip_string({a, b, c, d, e, f, g, h}) do
    Enum.map_join([a, b, c, d, e, f, g, h], ":", &Integer.to_string(&1, 16))
  end

  defp remote_ip_string(value) when is_binary(value), do: String.trim(value)
  defp remote_ip_string(_value), do: nil
end
