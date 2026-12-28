defmodule EirinchanWeb.BanList do
  @moduledoc false
  import Ecto.Query
  alias Eirinchan.{Pagination, Repo}
  alias Eirinchan.Bans.Ban

  def selected(ids, board_ids) do
    from(b in scoped(board_ids), where: b.id in ^ids) |> Repo.all()
  end

  defp scoped(ids), do: from(b in Ban, where: is_nil(b.board_id) or b.board_id in ^ids)

  def page(boards, filters, params, page, size) do
    ids = Enum.map(boards, & &1.id)
    by_id = Map.new(boards, &{&1.id, &1})
    base = scoped(ids)

    base =
      if filters["only_mine"] == "1",
        do: from(b in base, where: not is_nil(b.board_id)),
        else: base

    now = DateTime.utc_now()

    base =
      if filters["only_not_expired"] == "1",
        do: from(b in base, where: b.active and (is_nil(b.expires_at) or b.expires_at > ^now)),
        else: base

    # Masked display values are computed by the presentation layer.
    if filters["search"] != "" or params["sort_by"] == "mask" do
      from(b in base,
        order_by: [desc: b.active, desc: b.inserted_at, desc: b.id],
        preload: [:mod_user]
      )
      |> Repo.all()
      |> Enum.map(&ban_list_row(&1, by_id))
      |> filter_ban_rows(filters["search"])
      |> sort_ban_rows(params["sort_by"], params["sort_dir"])
      |> Pagination.paginate(page, size)
    else
      total = Repo.aggregate(base, :count)
      pages = Pagination.page_count(total, size)

      if page > pages do
        {:error, :not_found}
      else
        ordered = order_query(base, params["sort_by"], params["sort_dir"])

        rows =
          from(b in ordered,
            limit: ^size,
            offset: ^((page - 1) * size),
            preload: [:mod_user]
          )
          |> Repo.all()
          |> Enum.map(&ban_list_row(&1, by_id))

        {:ok,
         %{entries: rows, total_entries: total, total_pages: pages, page: page, page_size: size}}
      end
    end
  end

  defp order_query(base, field, sort_dir) do
    direction = if sort_dir == "desc", do: :desc, else: :asc

    sorted =
      case field do
        "board" ->
          from(b in base,
            left_join: board in assoc(b, :board),
            order_by: [{^direction, fragment("lower(coalesce(?, '')) COLLATE \"C\"", board.uri)}]
          )

        "reason" ->
          from(b in base,
            order_by: [{^direction, fragment("lower(coalesce(?, '')) COLLATE \"C\"", b.reason)}]
          )

        "created" ->
          from(b in base, order_by: [{^direction, b.inserted_at}])

        _ ->
          base
      end

    from(b in sorted, order_by: [desc: b.active, desc: b.inserted_at, desc: b.id])
  end

  defp filter_ban_rows(rows, ""), do: rows

  defp filter_ban_rows(rows, search) do
    terms = String.split(String.downcase(search), ~r/\s+/, trim: true)

    Enum.filter(rows, fn row ->
      Enum.all?(terms, &ban_row_matches_term?(row, &1))
    end)
  end

  defp ban_row_matches_term?(row, term) do
    {fields, needle} =
      case Regex.run(~r/^(mask|reason|board|staff|message):(.*)$/, term) do
        [_, field, value] -> {[field], value}
        _ -> {["mask", "reason", "board", "staff", "message"], term}
      end

    Enum.any?(fields, fn field ->
      row
      |> ban_row_search_value(field)
      |> String.downcase()
      |> String.contains?(needle)
    end)
  end

  defp ban_row_search_value(row, "mask"), do: to_string(row.mask || "")
  defp ban_row_search_value(row, "reason"), do: to_string(row.reason || "")
  defp ban_row_search_value(row, "board"), do: to_string(row.board || "")
  defp ban_row_search_value(row, "staff"), do: to_string(row.staff || "")
  defp ban_row_search_value(row, "message"), do: to_string(row.message || "")

  defp sort_ban_rows(rows, sort_by, sort_dir)
       when sort_by in ["mask", "reason", "board", "created"] do
    direction = if sort_dir == "desc", do: :desc, else: :asc

    Enum.sort_by(rows, &ban_row_sort_value(&1, sort_by), direction)
  end

  defp sort_ban_rows(rows, _sort_by, _sort_dir), do: rows

  defp ban_row_sort_value(row, "mask"), do: String.downcase(to_string(row.mask || ""))
  defp ban_row_sort_value(row, "reason"), do: String.downcase(to_string(row.reason || ""))
  defp ban_row_sort_value(row, "board"), do: String.downcase(to_string(row.board || ""))
  defp ban_row_sort_value(row, "created"), do: row.created || 0

  def metadata(pagination) do
    page_items =
      1..pagination.total_pages
      |> Enum.map(&%{num: &1})
      |> Pagination.window(pagination.page)
      |> Enum.map(fn
        :ellipsis -> nil
        page -> page.num
      end)

    %{
      page: pagination.page,
      page_size: pagination.page_size,
      total_entries: pagination.total_entries,
      total_pages: pagination.total_pages,
      page_items: page_items
    }
  end

  defp ban_list_row(ban, boards_by_id) do
    board = Map.get(boards_by_id, ban.board_id)
    masked_ip = EirinchanWeb.IpPresentation.display_ip(ban.ip_subnet, nil)
    exact_ip? = is_binary(ban.ip_subnet) and not String.contains?(ban.ip_subnet, "/")
    cloak = Eirinchan.IpCrypt.cloak_ip(ban.ip_subnet)

    %{
      id: ban.id,
      access: true,
      active: ban.active,
      single_addr: exact_ip?,
      masked: false,
      mask: masked_ip,
      reason: ban.reason || "",
      board: if(board, do: board.uri, else: nil),
      created: DateTime.to_unix(ban.inserted_at),
      expires: ban.expires_at && DateTime.to_unix(ban.expires_at),
      username: ban.mod_user && ban.mod_user.username,
      staff: ban.mod_user && ban.mod_user.username,
      vstaff: false,
      seen: 0,
      message: "",
      history_url:
        if(exact_ip?,
          do: "/manage/ip/#{cloak}/browser",
          else: nil
        ),
      edit_url: "/manage/bans/#{ban.id}/browser"
    }
  end
end
