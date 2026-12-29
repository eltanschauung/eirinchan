defmodule EirinchanWeb.Plugs.RuntimeParsers do
  @moduledoc false

  import Plug.Conn, only: [send_resp: 3, halt: 1]

  @default_max_request_bytes 50_000_000
  @minimum_max_request_bytes 1_048_576
  @absolute_max_request_bytes 1_073_741_824

  # The media ceiling may be much larger than the amount of request data
  # that can safely be buffered for each concurrent request.
  @max_form_bytes 2 * 1024 * 1024
  @max_admin_bytes 8 * 1024 * 1024

  def init(opts), do: opts

  def call(conn, opts) do
    limit = configured_max_request_bytes()

    memory =
      min(
        limit,
        if(match?(["manage" | _], conn.path_info), do: @max_admin_bytes, else: @max_form_bytes)
      )

    # Plug accounts for multipart files and fields separately. Also check
    # the complete declared length before allocating buffers or temp files.
    case Plug.Conn.get_req_header(conn, "content-length") do
      [] ->
        :ok

      [size] when byte_size(size) <= 20 ->
        case Integer.parse(size) do
          {bytes, ""} when bytes >= 0 and bytes <= limit -> :ok
          _ -> raise Plug.Parsers.RequestTooLargeError
        end

      _ ->
        raise Plug.Parsers.RequestTooLargeError
    end

    parser_opts =
      opts
      |> Keyword.put(:length, memory)
      |> Keyword.update!(:parsers, fn parsers ->
        Enum.map(parsers, fn
          :multipart -> {:multipart, file_length: limit}
          parser -> parser
        end)
      end)
      |> Plug.Parsers.init()

    Plug.Parsers.call(conn, parser_opts)
  rescue
    Plug.Parsers.RequestTooLargeError ->
      conn
      |> send_resp(413, "Request body is too large.")
      |> halt()
  end

  def configured_max_request_bytes do
    case Application.get_env(:eirinchan, :max_request_bytes, @default_max_request_bytes) do
      value when is_integer(value) ->
        value
        |> max(@minimum_max_request_bytes)
        |> min(@absolute_max_request_bytes)

      _other ->
        @default_max_request_bytes
    end
  end
end
