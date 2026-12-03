defmodule Eirinchan.MinecraftPlayerCountTest do
  use ExUnit.Case, async: true

  alias Eirinchan.MinecraftPlayerCount

  test "returns the numeric counts and ignores names and descriptions" do
    body =
      Jason.encode!(%{
        "description" => "<script>ignored</script>",
        "players" => %{"online" => 1, "max" => 101, "sample" => [%{"name" => "ignored"}]}
      })

    assert query(frame(body)) == {:ok, %{player_count: 1, display: "1/101"}}

    assert query(frame(~s({"players":{"online":0,"max":101}}))) ==
             {:ok, %{player_count: 0, display: "0/101"}}

    assert query(frame(~s({"players":{"online":21,"max":20}}))) ==
             {:ok, %{player_count: 21, display: "21/20"}}
  end

  test "rejects oversized, malformed and nonnumeric packets" do
    assert query(varint(65_537)) == {:error, :status_unavailable}
    assert query(<<128, 128, 128>>) == {:error, :status_unavailable}
    assert query(<<3, 0, 2, ?{>>) == {:error, :invalid_frame}
    assert query(frame(~s({"players":{"online":"1","max":101}}))) == {:error, :invalid_status}
    assert query(frame(~s({"players":{"online":-1,"max":101}}))) == {:error, :invalid_status}
  end

  defp query(reply) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    on_exit(fn -> :gen_tcp.close(listener) end)
    {:ok, port} = :inet.port(listener)

    server =
      Task.async(fn ->
        {:ok, socket} = :gen_tcp.accept(listener, 1_000)
        {:ok, <<15, 0, 0, 9, "localhost", ^port::16, 1, 1, 0>>} = :gen_tcp.recv(socket, 18, 1_000)
        :ok = :gen_tcp.send(socket, reply)
        :gen_tcp.close(socket)
      end)

    result = MinecraftPlayerCount.query(port)
    Task.await(server)
    result
  end

  defp frame(body) do
    packet = IO.iodata_to_binary([<<0>>, varint(byte_size(body)), body])
    [varint(byte_size(packet)), packet]
  end

  defp varint(n) when n < 128, do: <<n>>
  defp varint(n), do: [<<rem(n, 128) + 128>>, varint(div(n, 128))]
end
