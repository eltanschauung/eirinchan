defmodule Eirinchan.ImportExport do
  @moduledoc """
  Version 1 portable snapshots of the listed database tables, for trusted operators.
  Treat snapshots as sensitive. Use the installation backup for full recovery,
  including uploads, configuration, secrets and tables outside this list.
  """

  @version 1
  @batch 500

  import Ecto.Query, only: [from: 2]

  alias Eirinchan.Repo

  @tables [
    {"boards", Eirinchan.Boards.BoardRecord},
    {"mod_users", Eirinchan.Moderation.ModUser},
    {"mod_board_accesses", Eirinchan.Moderation.ModBoardAccess},
    {"posts", Eirinchan.Posts.Post},
    {"post_files", Eirinchan.Posts.PostFile},
    {"cites", Eirinchan.Posts.Cite},
    {"nntp_references", Eirinchan.Posts.NntpReference},
    {"reports", Eirinchan.Reports.Report},
    {"bans", Eirinchan.Bans.Ban},
    {"ban_appeals", Eirinchan.Bans.Appeal},
    {"feedback", Eirinchan.Feedback.Entry},
    {"feedback_comments", Eirinchan.Feedback.Comment},
    {"news_entries", Eirinchan.News.Entry},
    {"noticeboard_entries", Eirinchan.Noticeboard.Entry},
    {"announcement_entries", Eirinchan.Announcement.Entry},
    {"custom_pages", Eirinchan.CustomPages.Page},
    {"ip_notes", Eirinchan.Moderation.IpNote},
    {"mod_messages", Eirinchan.Moderation.ModMessage},
    {"flood_entries", Eirinchan.Antispam.FloodEntry},
    {"search_queries", Eirinchan.Antispam.SearchQuery},
    {"build_jobs", Eirinchan.BuildQueue.Job}
  ]

  def export(opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    {:ok,
     %{
       version: @version,
       exported_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601(),
       tables:
         Map.new(@tables, fn {name, schema} ->
           rows =
             repo.all(from(row in schema, order_by: [asc: row.id]))
             |> Enum.map(&dump_row(schema, &1))

           {name, rows}
         end)
     }}
  end

  def export_file(path, opts \\ []) do
    repo = Keyword.get(opts, :repo, Repo)

    with :ok <- Eirinchan.SecureFile.atomic_write(path, &write_snapshot(&1, repo)) do
      {:ok, path}
    end
  end

  defp write_snapshot(io, repo) do
    nested? = repo.in_transaction?()

    result =
      repo.transaction(
        fn ->
          # A single consistent snapshot across cursors, even as posts arrive.
          unless nested?, do: repo.query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ")

          write!(repo, io, [
            ~s({"version":#{@version},"exported_at":),
            Jason.encode!(DateTime.utc_now()),
            ~s(,"tables":{)
          ])

          @tables
          |> Enum.with_index()
          |> Enum.each(fn {{name, schema}, index} ->
            write!(repo, io, [separator(index), Jason.encode!(name), ":["])

            from(row in schema, order_by: [asc: row.id])
            |> repo.stream(max_rows: @batch, timeout: :infinity)
            |> Stream.with_index()
            |> Stream.chunk_every(@batch)
            |> Enum.each(fn chunk ->
              write!(
                repo,
                io,
                Enum.map(chunk, fn {row, i} ->
                  [separator(i), Jason.encode_to_iodata!(dump_row(schema, row))]
                end)
              )
            end)

            write!(repo, io, "]")
          end)

          write!(repo, io, "}}")
        end,
        timeout: :infinity
      )

    case result do
      {:ok, :ok} -> :ok
      error -> error
    end
  end

  defp separator(0), do: ""
  defp separator(_index), do: ","

  defp write!(repo, io, data) do
    case :file.write(io, data) do
      :ok -> :ok
      {:error, reason} -> repo.rollback(reason)
    end
  end

  def import_file(path, opts \\ []) do
    with {:ok, body} <- File.read(path),
         {:ok, payload} <- Jason.decode(body) do
      import_data(payload, opts)
    end
  end

  def import_data(payload, opts \\ [])

  def import_data(payload, opts) when is_map(payload) do
    tables = payload[:tables] || payload["tables"]

    version = Map.get(payload, :version, Map.get(payload, "version", @version))

    cond do
      version != @version -> {:error, :unsupported_version}
      not is_map(tables) -> {:error, :invalid_payload}
      not Enum.all?(tables, &valid_table?/1) -> {:error, :invalid_payload}
      true -> do_import_data(tables, opts)
    end
  end

  def import_data(_, _), do: {:error, :invalid_payload}

  defp valid_table?({name, rows}) when is_list(rows) do
    with {_, schema} <- List.keyfind(@tables, name, 0) do
      fields = schema.__schema__(:fields)
      allowed = MapSet.new(fields ++ Enum.map(fields, &Atom.to_string/1))

      Enum.all?(rows, fn row ->
        is_map(row) and Enum.all?(Map.keys(row), &MapSet.member?(allowed, &1))
      end)
    else
      _ -> false
    end
  end

  defp valid_table?(_), do: false

  defp do_import_data(tables, opts) do
    repo = Keyword.get(opts, :repo, Repo)
    idempotent = Keyword.get(opts, :idempotent, true)
    dry_run = Keyword.get(opts, :dry_run, false)

    result =
      repo.transaction(fn ->
        counts =
          Enum.reduce(@tables, %{}, fn {name, schema}, acc ->
            insert_opts =
              if idempotent, do: [on_conflict: :nothing, conflict_target: [:id]], else: []

            count =
              Map.get(tables, name, [])
              |> Stream.chunk_every(@batch)
              |> Enum.reduce(0, fn batch, total ->
                rows = Enum.map(batch, &load_row(schema, &1))
                {inserted, _} = repo.insert_all(schema, rows, insert_opts)
                total + inserted
              end)

            Map.put(acc, name, count)
          end)

        if dry_run do
          repo.rollback({:dry_run, counts})
        else
          # PostgreSQL sequence changes survive rollback. Defer until all
          # batches succeeded, and never advance sequences on a dry run.
          for {name, schema} <- @tables, counts[name] > 0, do: maybe_reset_sequence(repo, schema)
          counts
        end
      end)

    case result do
      {:ok, counts} -> {:ok, counts}
      {:error, {:dry_run, counts}} -> {:ok, counts}
      {:error, reason} -> {:error, reason}
    end
  end

  def analyze_mysql_dump(path) do
    with {:ok, body} <- File.read(path) do
      create_tables =
        Regex.scan(~r/CREATE TABLE\s+`([^`]+)`/i, body, capture: :all_but_first)
        |> List.flatten()

      insert_tables =
        Regex.scan(~r/INSERT INTO\s+`([^`]+)`/i, body, capture: :all_but_first)
        |> List.flatten()

      discovered = Enum.uniq(create_tables ++ insert_tables)
      supported = Enum.filter(discovered, &supported_mysql_table?/1)

      {:ok,
       %{
         discovered_tables: discovered,
         supported_tables: supported,
         unsupported_tables: discovered -- supported
       }}
    end
  end

  defp supported_mysql_table?(table_name) do
    table_name in Enum.map(@tables, &elem(&1, 0))
  end

  defp dump_row(schema, row) do
    schema.__schema__(:fields)
    |> Enum.reduce(%{}, fn field, acc ->
      Map.put(acc, Atom.to_string(field), dump_value(Map.get(row, field)))
    end)
  end

  defp dump_value(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp dump_value(%NaiveDateTime{} = value), do: NaiveDateTime.to_iso8601(value)
  defp dump_value(value), do: value

  defp load_row(schema, row) do
    defaults = schema |> struct() |> Map.from_struct()

    schema.__schema__(:fields)
    |> Enum.reduce(%{}, fn field, acc ->
      key = Atom.to_string(field)

      value =
        cond do
          Map.has_key?(row, key) -> Map.get(row, key)
          Map.has_key?(row, field) -> Map.get(row, field)
          true -> Map.get(defaults, field)
        end

      Map.put(acc, field, load_value(schema.__schema__(:type, field), value))
    end)
  end

  defp load_value(:utc_datetime, value) when is_binary(value) do
    value |> DateTime.from_iso8601() |> elem(1) |> DateTime.truncate(:second)
  end

  defp load_value(:utc_datetime_usec, value) when is_binary(value) do
    value |> DateTime.from_iso8601() |> elem(1) |> DateTime.truncate(:microsecond)
  end

  defp load_value(_type, value), do: value

  defp maybe_reset_sequence(repo, schema) do
    table = schema.__schema__(:source)

    _ =
      repo.query!(
        "SELECT setval(pg_get_serial_sequence('#{table}', 'id'), COALESCE((SELECT MAX(id) FROM #{table}), 1), true)"
      )

    :ok
  end
end
