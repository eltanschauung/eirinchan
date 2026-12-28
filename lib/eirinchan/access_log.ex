defmodule Eirinchan.AccessLog do
  @moduledoc false

  use GenServer

  require Logger

  @reopen_interval_ms 5_000

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def write(line, server \\ __MODULE__) do
    GenServer.call(server, {:write, IO.iodata_to_binary(line)}, 5_000)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  # HTTP responses must not wait for disk or retention. Keep synchronous
  # writes available to callers that need confirmation.
  def enqueue(line) do
    case :persistent_term.get(__MODULE__, nil) do
      {pid, counters} ->
        if :atomics.add_get(counters, 1, 1) <= 4096 do
          GenServer.cast(pid, {:write, IO.iodata_to_binary(line)})
        else
          :atomics.sub(counters, 1, 1)
          :atomics.add(counters, 2, 1)
          {:error, :overloaded}
        end

      nil ->
        {:error, :unavailable}
    end
  end

  def purge_older_than(%DateTime{} = cutoff, server \\ __MODULE__) do
    GenServer.call(server, {:purge_older_than, cutoff}, 120_000)
  end

  def stats(server \\ __MODULE__) do
    GenServer.call(server, :stats)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  @impl true
  def init(opts) do
    path = Keyword.get(opts, :path) || Application.fetch_env!(:eirinchan, :access_log_path)
    path = Path.expand(path)

    counters = :atomics.new(2, [])

    if Keyword.get(opts, :name, __MODULE__) == __MODULE__,
      do: :persistent_term.put(__MODULE__, {self(), counters})

    state = %{
      counters: counters,
      path: path,
      io: nil,
      reopen_after: 0,
      writes: 0,
      write_errors: 0,
      purge: nil,
      purged_lines: 0
    }

    {:ok, open_log(state)}
  end

  @impl true
  def handle_cast({:write, line}, state) do
    :atomics.sub(state.counters, 1, 1)

    case write_line(maybe_reopen(state), line) do
      {:ok, next} -> {:noreply, next}
      {:error, _, next} -> {:noreply, next}
    end
  end

  @impl true
  def handle_call({:write, line}, _from, state) do
    state = maybe_reopen(state)

    case write_line(state, line) do
      {:ok, state} -> {:reply, :ok, state}
      {:error, reason, state} -> {:reply, {:error, reason}, state}
    end
  end

  def handle_call({:purge_older_than, _}, _from, %{purge: purge} = state) when purge != nil,
    do: {:reply, {:error, :busy}, state}

  def handle_call({:purge_older_than, cutoff}, from, state) do
    case begin_purge(state.path, cutoff, from) do
      {:ok, purge} ->
        send(self(), :compact)
        {:noreply, %{state | purge: purge}}

      {:error, :enoent} ->
        {:reply, {:ok, 0}, state}

      error ->
        {:reply, error, state}
    end
  end

  def handle_call(:stats, _from, state) do
    stats = Map.take(state, [:writes, :write_errors, :purged_lines])
    {:reply, Map.put(stats, :dropped, :atomics.get(state.counters, 2)), state}
  end

  # Yield between batches so queued writes keep reaching the current file.
  # Only the final rename requires the append handle to be closed.
  @impl true
  def handle_info(:compact, %{purge: purge} = state) do
    case compact(purge, 512) do
      {:more, next} ->
        send(self(), :compact)
        {:noreply, %{state | purge: next}}

      {:done, removed} ->
        closed = close_log(state)
        result = with :ok <- File.rename(purge.temp, state.path), do: {:ok, removed}
        finish_purge(closed, result)

      error ->
        finish_purge(state, error)
    end
  end

  @impl true
  def terminate(_reason, state) do
    if Process.whereis(__MODULE__) == self(), do: :persistent_term.erase(__MODULE__)
    if state.purge, do: discard_purge(state.purge)
    _ = close_log(state)
    :ok
  end

  defp write_line(%{io: nil} = state, _line) do
    {:error, :unavailable, %{state | write_errors: state.write_errors + 1}}
  end

  defp write_line(%{io: io} = state, line) do
    case IO.write(io, line) do
      :ok ->
        {:ok, %{state | writes: state.writes + 1}}

      {:error, reason} ->
        Logger.error("failed to write access log: #{inspect(reason)}")

        {:error, reason,
         state
         |> close_log()
         |> Map.put(:reopen_after, monotonic_milliseconds() + @reopen_interval_ms)
         |> Map.update!(:write_errors, &(&1 + 1))}
    end
  rescue
    error ->
      Logger.error("failed to write access log: #{Exception.message(error)}")

      {:error, error,
       state
       |> close_log()
       |> Map.put(:reopen_after, monotonic_milliseconds() + @reopen_interval_ms)
       |> Map.update!(:write_errors, &(&1 + 1))}
  end

  defp maybe_reopen(%{io: nil, reopen_after: reopen_after} = state) do
    if monotonic_milliseconds() >= reopen_after, do: open_log(state), else: state
  end

  defp maybe_reopen(state), do: state

  defp open_log(state) do
    File.mkdir_p!(Path.dirname(state.path))

    case File.open(state.path, [:append, :utf8]) do
      {:ok, io} ->
        _ = File.chmod(state.path, 0o600)
        %{state | io: io, reopen_after: 0}

      {:error, reason} ->
        Logger.error("failed to open access log: #{inspect(reason)}")
        %{state | io: nil, reopen_after: monotonic_milliseconds() + @reopen_interval_ms}
    end
  rescue
    error ->
      Logger.error("failed to open access log: #{Exception.message(error)}")
      %{state | io: nil, reopen_after: monotonic_milliseconds() + @reopen_interval_ms}
  end

  defp close_log(%{io: nil} = state), do: state

  defp close_log(%{io: io} = state) do
    _ = File.close(io)
    %{state | io: nil}
  end

  defp begin_purge(path, cutoff, from) do
    temp = path <> ".purge-" <> Base.url_encode64(:crypto.strong_rand_bytes(12), padding: false)

    with {:ok, input} <- File.open(path, [:read, :binary, :raw, :read_ahead]) do
      case File.open(temp, [:write, :exclusive, :binary, :raw]) do
        {:ok, output} ->
          purge = %{
            input: input,
            output: output,
            temp: temp,
            from: from,
            cutoff: cutoff,
            removed: 0
          }

          case File.chmod(temp, 0o600) do
            :ok ->
              {:ok, purge}

            error ->
              discard_purge(purge)
              error
          end

        error ->
          File.close(input)
          error
      end
    end
  end

  defp compact(purge, 0), do: {:more, purge}

  defp compact(purge, remaining) do
    case :file.read_line(purge.input) do
      {:ok, line} ->
        if expired_line?(line, purge.cutoff) do
          compact(%{purge | removed: purge.removed + 1}, remaining - 1)
        else
          with :ok <- :file.write(purge.output, line), do: compact(purge, remaining - 1)
        end

      :eof ->
        with :ok <- :file.sync(purge.output), do: {:done, purge.removed}

      error ->
        error
    end
  end

  defp finish_purge(state, result) do
    discard_purge(state.purge)

    removed =
      case result do
        {:ok, count} -> count
        _ -> 0
      end

    next = %{state | purge: nil, purged_lines: state.purged_lines + removed}
    next = if next.io, do: next, else: open_log(next)
    GenServer.reply(state.purge.from, result)
    {:noreply, next}
  end

  defp discard_purge(purge) do
    File.close(purge.input)
    File.close(purge.output)
    File.rm(purge.temp)
  end

  defp expired_line?(line, cutoff) do
    case parse_timestamp(line) do
      {:ok, timestamp} -> DateTime.compare(timestamp, cutoff) == :lt
      :error -> false
    end
  end

  @months %{
    "Jan" => 1,
    "Feb" => 2,
    "Mar" => 3,
    "Apr" => 4,
    "May" => 5,
    "Jun" => 6,
    "Jul" => 7,
    "Aug" => 8,
    "Sep" => 9,
    "Oct" => 10,
    "Nov" => 11,
    "Dec" => 12
  }

  defp parse_timestamp(line) do
    pattern =
      ~r/\[(\d{2})\/([A-Z][a-z]{2})\/(\d{4}):(\d{2}):(\d{2}):(\d{2}) \+0000\]/

    with [_, day, month, year, hour, minute, second] <- Regex.run(pattern, line),
         month_number when is_integer(month_number) <- Map.get(@months, month),
         {:ok, date} <- Date.new(to_integer(year), month_number, to_integer(day)),
         {:ok, time} <- Time.new(to_integer(hour), to_integer(minute), to_integer(second)),
         {:ok, timestamp} <- DateTime.new(date, time, "Etc/UTC") do
      {:ok, timestamp}
    else
      _ -> :error
    end
  end

  defp to_integer(value), do: String.to_integer(value)
  defp monotonic_milliseconds, do: System.monotonic_time(:millisecond)
end
