defmodule Eirinchan.IpMatching do
  @moduledoc false

  import Ecto.Query, only: [dynamic: 2]

  # Exact canonical IPv4 entries can be ruled out in SQL. Keep networks,
  # alternate spellings and IPv6 for the same normalized matcher as before.
  def candidates(ip, column) do
    case normalize_ip(ip) do
      {_, _, _, _} = address ->
        exact = address |> :inet.ntoa() |> to_string()
        dynamic([row], field(row, ^column) == ^exact or
          fragment("? !~ '^(0|[1-9][0-9]{0,2})([.](0|[1-9][0-9]{0,2})){3}$'", field(row, ^column)))
      _ ->
        dynamic([row], not is_nil(field(row, ^column)))
    end
  end

  def match?(ip, entries) do
    Enum.any?(List.wrap(entries), &entry_match?(ip, &1))
  end

  def entry_match?(ip, entry) do
    value = to_string(entry)

    if String.contains?(value, "/") do
      ip_in_cidr?(ip, value)
    else
      parsed = normalize_ip(ip)
      not is_nil(parsed) and parsed == normalize_ip(value)
    end
  end

  def normalize_ip(ip) do
    case parse_ip(ip) do
      {:ok, parsed} -> normalize_mapped_ipv4(parsed)
      _ -> nil
    end
  end

  def parse_ip(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.to_charlist()
    |> :inet.parse_address()
    |> case do
      {:ok, parsed} -> {:ok, normalize_mapped_ipv4(parsed)}
      other -> other
    end
  end

  def parse_ip(value) when is_tuple(value), do: {:ok, normalize_mapped_ipv4(value)}
  def parse_ip(_value), do: :error

  def ip_in_cidr?(ip, cidr) do
    with [address, prefix] <- String.split(to_string(cidr), "/", parts: 2),
         {prefix_size, ""} <- Integer.parse(prefix),
         {:ok, normalized_ip} <- parse_ip(ip),
         {:ok, ip_binary} <- ip_to_binary(normalized_ip),
         {:ok, network_ip} <- parse_ip(address),
         {:ok, network_binary} <- ip_to_binary(network_ip),
         true <- byte_size(ip_binary) == byte_size(network_binary),
         true <- prefix_size >= 0 and prefix_size <= byte_size(ip_binary) * 8 do
      <<ip_prefix::bitstring-size(^prefix_size), _::bitstring>> = ip_binary
      <<network_prefix::bitstring-size(^prefix_size), _::bitstring>> = network_binary
      ip_prefix == network_prefix
    else
      _ -> false
    end
  end

  defp ip_to_binary({a, b, c, d}), do: {:ok, <<a, b, c, d>>}

  defp ip_to_binary({a, b, c, d, e, f, g, h}) do
    {:ok, <<a::16, b::16, c::16, d::16, e::16, f::16, g::16, h::16>>}
  end

  defp ip_to_binary(value) when is_binary(value) do
    case parse_ip(value) do
      {:ok, parsed} -> ip_to_binary(parsed)
      _ -> :error
    end
  end

  defp ip_to_binary(_value), do: :error

  defp normalize_mapped_ipv4({0, 0, 0, 0, 0, 65_535, upper, lower}) do
    {
      Bitwise.band(Bitwise.bsr(upper, 8), 0xFF),
      Bitwise.band(upper, 0xFF),
      Bitwise.band(Bitwise.bsr(lower, 8), 0xFF),
      Bitwise.band(lower, 0xFF)
    }
  end

  defp normalize_mapped_ipv4(ip), do: ip
end
