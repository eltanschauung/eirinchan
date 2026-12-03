defmodule Eirinchan.MinecraftPlayerCount do
  @moduledoc false

  use GenServer

  alias Eirinchan.Settings

  @interval 30_000
  @timeout 1_000
  @max_packet 65_536
  @max_players 2_147_483_647

  def start_link(_opts), do: GenServer.start_link(__MODULE__, [], name: __MODULE__)

  def enabled?(message) when is_binary(message) do
    String.contains?(message, ["{minecraft_display}", "{if minecraft_display"])
  end

  def enabled?(_message), do: false

  def snapshot do
    case :ets.lookup(__MODULE__, :stats) do
      [{:stats, stats}] -> stats
      [] -> unavailable()
    end
  rescue
    ArgumentError -> unavailable()
  end

  defp unavailable, do: %{player_count: 0, display: "unavailable"}

  @impl true
  def init([]) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    send(self(), :poll)
    {:ok, nil}
  end

  @impl true
  def handle_info(:poll, state) do
    stats =
      if enabled?(Map.get(Settings.current_instance_config(), :global_message)) do
        case query(25_565) do
          {:ok, stats} -> stats
          {:error, _reason} -> unavailable()
        end
      else
        unavailable()
      end

    :ets.insert(__MODULE__, {:stats, stats})
    Process.send_after(self(), :poll, @interval)
    {:noreply, state}
  end

  @doc false
  def query(port) do
    deadline = System.monotonic_time(:millisecond) + @timeout
    options = [:binary, active: false, send_timeout: @timeout, send_timeout_close: true]

    with {:ok, socket} <- :gen_tcp.connect({127, 0, 0, 1}, port, options, @timeout) do
      try do
        # Protocol zero is sufficient for status. This sends no login request.
        handshake = <<0, 0, 9, "localhost", port::16, 1>>

        with :ok <- :gen_tcp.send(socket, [<<byte_size(handshake)>>, handshake, <<1, 0>>]),
             {:ok, length} when length in 1..@max_packet <- packet_length(socket, deadline, 0, 0),
             {:ok, packet} <- recv(socket, length, deadline) do
          parse_packet(packet)
        else
          _ -> {:error, :status_unavailable}
        end
      after
        :gen_tcp.close(socket)
      end
    end
  end

  defp packet_length(_socket, _deadline, 21, _length), do: {:error, :invalid_frame}

  defp packet_length(socket, deadline, shift, length) do
    with {:ok, <<more::1, part::7>>} <- recv(socket, 1, deadline) do
      length = length + Bitwise.bsl(part, shift)

      if more == 0, do: {:ok, length}, else: packet_length(socket, deadline, shift + 7, length)
    end
  end

  defp recv(socket, bytes, deadline) do
    case deadline - System.monotonic_time(:millisecond) do
      remaining when remaining > 0 -> :gen_tcp.recv(socket, bytes, remaining)
      _ -> {:error, :timeout}
    end
  end

  defp parse_packet(<<0, 0::1, size::7, body::binary-size(size)>>), do: parse_status(body)

  defp parse_packet(<<0, 1::1, low::7, 0::1, high::7, body::binary>>)
       when byte_size(body) == low + high * 128,
       do: parse_status(body)

  defp parse_packet(<<0, 1::1, low::7, 1::1, mid::7, 0::1, high::7, body::binary>>)
       when byte_size(body) == low + mid * 128 + high * 16_384,
       do: parse_status(body)

  defp parse_packet(_packet), do: {:error, :invalid_frame}

  defp parse_status(body) do
    case Jason.decode(body) do
      {:ok, %{"players" => %{"online" => count, "max" => limit}}}
      when is_integer(count) and count in 0..@max_players and
             is_integer(limit) and limit in 0..@max_players ->
        {:ok, %{player_count: count, display: "#{count}/#{limit}"}}

      _ ->
        {:error, :invalid_status}
    end
  end
end
