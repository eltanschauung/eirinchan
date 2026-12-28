defmodule Eirinchan.SecureFile do
  @moduledoc false

  @default_mode 0o600

  def atomic_write(path, contents, opts \\ []) when is_binary(path) do
    mode = Keyword.get(opts, :mode, @default_mode)
    directory = Path.dirname(path)
    temporary = temporary_path(path)

    with :ok <- File.mkdir_p(directory),
         {:ok, io} <- File.open(temporary, [:write, :binary, :exclusive]) do
      try do
        with :ok <- write_and_close(io, temporary, contents, mode) do
          File.rename(temporary, path)
        end
      after
        File.rm(temporary)
      end
    end
  end

  defp write_and_close(io, path, contents, mode) do
    result =
      try do
        with :ok <- File.chmod(path, mode),
             :ok <- write(io, contents) do
          :file.sync(io)
        end
      catch
        kind, reason ->
          File.close(io)
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    closed = File.close(io)
    if result == :ok, do: closed, else: result
  end

  defp write(io, writer) when is_function(writer, 1), do: writer.(io)
  defp write(io, contents), do: IO.binwrite(io, contents)

  defp temporary_path(path) do
    suffix = System.unique_integer([:positive, :monotonic])
    Path.join(Path.dirname(path), ".#{Path.basename(path)}.#{suffix}.tmp")
  end
end
