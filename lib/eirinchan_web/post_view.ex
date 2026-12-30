defmodule EirinchanWeb.PostView do
  @moduledoc false

  import Phoenix.HTML, only: [html_escape: 1, safe_to_string: 1]

  @local_quote_regex ~r/(^|[\s(])&gt;&gt;(\d+?)((?=[\s,.)?!])|$)/m
  @raw_local_quote_regex ~r/(^|[\s(])>>(\d+?)((?=[\s,.)?!])|$)/m

  alias Eirinchan.{Boardlist, Boards, CountryCodes, CredentialHash, PosterIds, Posts}
  alias Eirinchan.Moderation
  alias Eirinchan.Posts.Email, as: PostsEmail
  alias Eirinchan.Posts.Post
  alias Eirinchan.Posts.PublicIds
  alias Eirinchan.Posts.PostFile
  alias EirinchanWeb.{BoardlistPresenter, FragmentHash, HtmlSanitizer}
  alias Eirinchan.ThreadPaths
  alias Eirinchan.WhaleStickers
  alias EirinchanWeb.{IpPresentation, ManageSecurity, ModeratorPermissions}

  @deleted_file_sentinel "deleted"
  @filename_title_limit 256

  def template_assigns(board, post, config) do
    %{
      board: board,
      board_title: board.title,
      post: post,
      config: config
    }
  end

  def post_title(_board, post, config) do
    cond do
      present?(post.subject) ->
        post.subject

      config.fileboard && present?(post.file_name) ->
        post.file_name

      is_nil(post.thread_id) ->
        "Thread ##{PublicIds.public_id(post)}"

      true ->
        "Reply ##{PublicIds.public_id(post)}"
    end
  end

  def show_body?(post, config) do
    present?(post.body) or not config.fileboard
  end

  def fileboard_summary(post) do
    count = media_count(post)
    noun = if count == 1, do: "file", else: "files"
    "#{count} #{noun}"
  end

  def show_fileboard_summary?(post), do: media_count(post) > 0

  def feedback_actions do
    [
      %{key: "mark_read", label: "Mark as Read", method: "PATCH"},
      %{key: "add_note", label: "Add Note", method: "POST"},
      %{key: "delete", label: "Delete", method: "DELETE"}
    ]
  end

  def display_name(post, config) do
    case normalize_string(post.name) do
      nil -> config.anonymous
      value -> value
    end
  end

  def name_html(post, config) do
    name_html(display_name(post, config), Map.get(post, :email), config)
  end

  def name_html(name, email, config) do
    inner = ~s(<span class="name">#{html_escape_to_string(name)}</span>)

    if email_link?(email, config) do
      ~s(<a class="email" href="mailto:#{html_escape_to_string(email)}">#{inner}</a>)
    else
      inner
    end
  end

  def email_link?(email, config) when is_binary(email) do
    trimmed = String.trim(email)

    trimmed != "" and
      Map.get(config, :hide_email, false) != true and
      (Map.get(config, :hide_sage, false) != true or not PostsEmail.sage?(trimmed))
  end

  def email_link?(_email, _config), do: false

  def board_heading(board), do: "/#{board.uri}/ - #{board.title}"

  def thread_path(board, post, config), do: ThreadPaths.thread_path(board, post, config)

  def thread_summary_path(board, %{thread: %Post{} = thread} = summary, config) do
    ThreadPaths.preferred_thread_path(board, thread, config,
      has_noko50: Map.get(summary, :has_noko50),
      reply_count: Map.get(summary, :reply_count, 0)
    )
  end

  def public_post_id(post), do: PublicIds.public_id(post)

  def post_fragment_context(board, %Post{} = thread, config_digest, moderator, secure_token, mobile?) do
    %{
      stamp:
        FragmentHash.data_digest({
          Map.take(board, [:id, :uri]),
          %{id: thread.id, public_id: public_post_id(thread), slug: thread.slug},
          config_digest,
          moderator,
          secure_token,
          mobile?
        }),
      visible_ip?: can_view_ip?(moderator, board)
    }
  end

  def post_fragment_version(post, backlinks_map, %{stamp: context_stamp} = context) do
    payload =
      :erlang.term_to_binary(
        {
          context_stamp,
          post_fragment_fields(post, Map.get(context, :visible_ip?, false)),
          post_fragment_files(post),
          Map.get(backlinks_map, public_post_id(post), []),
          post_fragment_ownership(post, Map.get(context, :own_post_ids, MapSet.new()))
        },
        [:deterministic]
      )

    CredentialHash.fingerprint(payload, :post_fragment_version, 43)
  end

  def thread_preview_version(summary, backlinks_map, context) do
    versions =
      [summary.thread | summary.replies]
      |> Enum.map(&post_fragment_version(&1, backlinks_map, context))

    FragmentHash.term_digest({
      :thread_preview_v1,
      versions,
      summary.reply_count,
      summary.image_count,
      summary.omitted_posts,
      summary.omitted_images,
      summary.has_noko50,
      summary.last_count
    })
  end

  defp post_fragment_ownership(post, own_post_ids) do
    if MapSet.size(own_post_ids) == 0 do
      {false, []}
    else
      quoted_owned_ids =
        (post.body || "")
        |> extract_local_quote_ids()
        |> Enum.filter(&MapSet.member?(own_post_ids, &1))
        |> Enum.sort()

      {MapSet.member?(own_post_ids, public_post_id(post)), quoted_owned_ids}
    end
  end

  defp post_fragment_fields(%Post{} = post, visible_ip?) do
    fields =
      post
      |> Map.take(Post.__schema__(:fields))
      |> Map.drop([:password, :ip_subnet, :proxy, :legacy_import_id, :user_agent])

    if visible_ip?, do: Map.put(fields, :ip_subnet, post.ip_subnet), else: fields
  end

  defp post_fragment_files(%Post{extra_files: files}) when is_list(files) do
    Enum.map(files, &Map.take(&1, PostFile.__schema__(:fields)))
  end

  defp post_fragment_files(_post), do: []

  def reply_path(board, thread, post, config, mode \\ :post) do
    public_post_id = PublicIds.public_id(post)

    suffix =
      case mode do
        :quote -> "#q#{public_post_id}"
        _ -> "#p#{public_post_id}"
      end

    thread_path(board, thread, config) <> suffix
  end

  def post_number_links_html(post_id, post_href, quote_href, attrs \\ [], quote_mode \\ :inline) do
    EirinchanWeb.PostComponents.post_number_links_html(%{
      post_id: post_id,
      post_href: post_href,
      quote_href: quote_href,
      quote_mode: quote_mode,
      quote_to: Keyword.get(attrs, :data_quote_to),
      quick_reply_thread: Keyword.get(attrs, :data_quick_reply_thread)
    })
  end

  def poster_identity_badge(post, config), do: PosterIds.badge(post, config)
  def poster_id(post, config), do: PosterIds.poster_id(post, config)

  def poster_identity_class(%{class: class}) when is_binary(class) and class != "", do: class
  def poster_identity_class(_badge), do: "poster_id"

  def poster_identity_style(%{style: style}) when is_binary(style) and style != "", do: style
  def poster_identity_style(_badge), do: nil

  def poster_identity_label(%{label: label}) when is_binary(label), do: label
  def poster_identity_label(_badge), do: nil

  def standard_poster_identity?(%{kind: :standard}), do: true
  def standard_poster_identity?(_badge), do: false

  def backlinks_html(post, backlinks_map \\ %{}) do
    EirinchanWeb.PostComponents.backlinks_html(%{
      post: post,
      backlinks_map: backlinks_map
    })
  end

  def boardlist_groups(boards, opts \\ []) do
    boards
    |> Boardlist.configured_groups(opts)
    |> BoardlistPresenter.expand_groups(boards, opts)
  end

  def default_boardlist_groups(boards) do
    [
      Enum.map(boards, fn board ->
        %{
          href: "/#{board.uri}/index.html",
          label: board.uri,
          title: board.title
        }
      end),
      [%{href: "/", label: "Home", title: "Home"}]
    ]
    |> Enum.reject(&(&1 == []))
  end

  def post_flags(post, config) do
    if Map.get(config, :display_flags, true) do
      do_post_flags(post, config)
    else
      []
    end
  end

  def flag_style(config) do
    case Map.get(config, :flag_style) do
      value when is_binary(value) and value != "" -> value
      _ -> nil
    end
  end

  defp do_post_flags(post, config) do
    Enum.zip(post.flag_codes || [], post.flag_alts || [])
    |> Enum.map(fn {code, alt} ->
      %{
        code: code,
        alt: alt,
        filter_label: CountryCodes.primary_name_for_code(code) || alt,
        src: flag_path(code, config),
        search_terms_json: code |> CountryCodes.search_terms_for_code() |> Jason.encode!()
      }
    end)
  end

  def state_icons(post, config) do
    []
    |> maybe_add_icon(post.sticky, config.image_sticky, "Important")
    |> maybe_add_icon(post.locked, config.image_locked, "Locked")
    |> maybe_add_icon(post.cycle, config.image_cyclical, "Cyclical")
    |> maybe_add_icon(
      Map.get(config, :early_404_gap, false) and post.inactive,
      config.image_gap,
      "This thread is inactive and will enter a gap soon."
    )
  end

  def formatted_timestamp(post, config \\ %{})

  def formatted_timestamp(%{inserted_at: %NaiveDateTime{} = inserted_at}, config) do
    inserted_at
    |> DateTime.from_naive!("Etc/UTC")
    |> display_datetime(config)
    |> Calendar.strftime("%m/%d/%y (%a) %H:%M:%S")
  end

  def formatted_timestamp(%{inserted_at: %DateTime{} = inserted_at}, config) do
    inserted_at
    |> display_datetime(config)
    |> Calendar.strftime("%m/%d/%y (%a) %H:%M:%S")
  end

  def formatted_timestamp(_post, _config), do: ""

  def iso_timestamp(%{inserted_at: %DateTime{} = inserted_at}),
    do: DateTime.to_iso8601(inserted_at)

  def iso_timestamp(%{inserted_at: %NaiveDateTime{} = inserted_at}),
    do: NaiveDateTime.to_iso8601(inserted_at)

  def iso_timestamp(_post), do: nil

  def relative_timestamp(%{inserted_at: %NaiveDateTime{} = inserted_at}) do
    inserted_at
    |> DateTime.from_naive!("Etc/UTC")
    |> relative_timestamp_string()
  end

  def relative_timestamp(%{inserted_at: %DateTime{} = inserted_at}) do
    relative_timestamp_string(inserted_at)
  end

  def relative_timestamp(_post), do: ""

  def unix_timestamp(%DateTime{} = value), do: DateTime.to_unix(value)

  def unix_timestamp(%NaiveDateTime{} = value),
    do: value |> DateTime.from_naive!("Etc/UTC") |> DateTime.to_unix()

  def unix_timestamp(_value), do: 0

  def ip_link_html(post, board, moderator) do
    if can_view_ip?(moderator, board) and present?(post.ip_subnet) do
      ip = IpPresentation.display_ip(post.ip_subnet, moderator)

      ~s( [<a class="ip-link" style="margin:0;" href="/mod.php?/IP/#{html_escape_to_string(ip)}">#{html_escape_to_string(ip)}</a>])
    else
      nil
    end
  end

  def can_view_ip?(moderator, board \\ nil)

  def can_view_ip?(nil, _board), do: false

  def can_view_ip?(moderator, nil) do
    ModeratorPermissions.allowed?(moderator, :show_ip_global)
  end

  def can_view_ip?(moderator, board) do
    can_moderate?(moderator, board, :show_ip)
  end

  def post_controls_html(post, board, moderator, session_token) do
    EirinchanWeb.PostComponents.post_controls_html(%{
      post: post,
      board: board,
      moderator: moderator,
      secure_manage_token: session_token
    })
  end

  def reply_html(
        post,
        board,
        thread,
        config,
        moderator \\ nil,
        session_token \\ nil,
        backlinks_map \\ %{},
        own_post_ids \\ MapSet.new(),
        show_yous \\ false,
        mobile_client? \\ false
      ) do
    EirinchanWeb.PostComponents.reply_html(%{
      post: post,
      board: board,
      thread: thread,
      config: config,
      moderator: moderator,
      secure_manage_token: session_token,
      backlinks_map: backlinks_map,
      own_post_ids: own_post_ids,
      show_yous: show_yous,
      mobile_client?: mobile_client?
    })
  end

  def file_size_text(file), do: human_file_size(Map.get(file, :file_size))
  def file_dimensions(file), do: dimensions(file)
  def file_class(post), do: if(media_count(post) > 1, do: "file multifile", else: "file")

  def file_image_html(file, config, opts \\ []) do
    EirinchanWeb.PostComponents.file_image_html(%{
      file: file,
      config: config,
      op?: Keyword.get(opts, :op, false)
    })
  end

  def post_container_style(post), do: if(media_count(post) > 1, do: "clear:both", else: nil)
  def reply_body_style(reply, config), do: body_style(reply, config)

  def media_entries(post, config) do
    embed_entries =
      if has_embed?(post) do
        [
          %{
            kind: :embed,
            position: 0,
            embed: post.embed,
            embed_html: embed_html(post, config),
            thumb_path: youtube_thumbnail(post.embed)
          }
        ]
      else
        []
      end

    file_entries =
      post
      |> all_files()
      |> Enum.with_index(length(embed_entries))
      |> Enum.map(fn {file, index} ->
        Map.put(file, :kind, :file)
        |> Map.put(:position, index)
      end)

    embed_entries ++ file_entries
  end

  def file_controls_html(post, file, board, moderator, session_token) do
    html =
      EirinchanWeb.PostComponents.file_controls_html(%{
        post: post,
        file: file,
        board: board,
        moderator: moderator,
        secure_manage_token: session_token
      })

    if blank_fragment?(html), do: nil, else: html
  end

  def post_controls(post, board, moderator, session_token) do
    if can_render_controls?(moderator, board) do
      []
      |> maybe_add_control_entry(
        can_moderate?(moderator, board, :delete),
        fn -> control_entry(post, board, session_token, :delete, :confirm) end
      )
      |> maybe_add_control_entry(
        can_moderate?(moderator, board, :deletebyip),
        fn -> control_entry(post, board, session_token, :deletebyip, :confirm) end
      )
      |> maybe_add_control_entry(
        can_moderate?(moderator, board, :ban24) and present?(post.ip_subnet),
        fn -> control_entry(post, board, session_token, :ban24, :confirm) end
      )
      |> maybe_add_control_entry(
        can_moderate?(moderator, board, :ban),
        fn -> control_entry(post, board, session_token, :ban, :plain) end
      )
      |> maybe_add_control_entry(
        can_moderate?(moderator, board, :bandelete),
        fn -> control_entry(post, board, session_token, :bandelete, :plain) end
      )
      |> maybe_add_control_entry(
        thread_op?(post) and can_moderate?(moderator, board, :sticky),
        fn -> control_entry(post, board, session_token, :sticky, :confirm) end
      )
      |> maybe_add_control_entry(
        thread_op?(post) and can_moderate?(moderator, board, :bumplock),
        fn -> control_entry(post, board, session_token, :bumplock, :confirm) end
      )
      |> maybe_add_control_entry(
        thread_op?(post) and can_moderate?(moderator, board, :lock),
        fn -> control_entry(post, board, session_token, :lock, :confirm) end
      )
      |> maybe_add_control_entry(
        can_moderate?(moderator, board, :move),
        fn -> control_entry(post, board, session_token, :move, :plain) end
      )
      |> maybe_add_control_entry(
        thread_op?(post) and can_moderate?(moderator, board, :cycle),
        fn -> control_entry(post, board, session_token, :cycle, :confirm) end
      )
      |> maybe_add_control_entry(
        can_moderate?(moderator, board, :editpost),
        fn -> control_entry(post, board, session_token, :editpost, :plain) end
      )
    else
      []
    end
  end

  def file_controls(post, file, board, moderator, session_token) do
    if present?(Map.get(file, :file_path)) and not deleted_file?(file) do
      []
      |> maybe_add_control_entry(
        can_moderate?(moderator, board, :deletefile),
        fn -> file_control_entry(post, file, board, session_token, :deletefile) end
      )
      |> maybe_add_control_entry(
        not Map.get(file, :spoiler, false) and can_moderate?(moderator, board, :spoilerimage),
        fn -> file_control_entry(post, file, board, session_token, :spoilerimage) end
      )
    else
      []
    end
  end

  def embed_entry?(%{kind: :embed}), do: true
  def embed_entry?(_entry), do: false

  def media_multifile?(post), do: media_count(post) > 1

  def catalog_label(post, config) do
    cond do
      present?(post.subject) -> post.subject
      config.fileboard && present?(post.file_name) -> post.file_name
      true -> nil
    end
  end

  def all_files(post) do
    primary =
      if renderable_file?(post) do
        [
          %{
            file_name: post.file_name,
            file_path: post.file_path,
            thumb_path: post.thumb_path,
            file_size: post.file_size,
            file_type: post.file_type,
            image_width: post.image_width,
            image_height: post.image_height,
            spoiler: Map.get(post, :spoiler, false)
          }
        ]
      else
        []
      end

    primary ++ extra_files(post)
  end

  def file_display_name(file) do
    file.file_name ||
      case Map.get(file, :file_path) do
        nil -> "upload"
        path -> Path.basename(path)
      end
  end

  def stored_file_name(file) do
    file
    |> Map.get(:file_path)
    |> case do
      nil -> file_display_name(file)
      @deleted_file_sentinel -> file_display_name(file)
      path -> Path.basename(path)
    end
  end

  def file_link_class(file) do
    if expandable_image?(file), do: nil, else: "file"
  end

  def video_file?(file) do
    ext =
      file
      |> file_display_name()
      |> String.downcase()
      |> Path.extname()

    cond do
      ext in [".webm", ".mp4"] ->
        true

      is_binary(Map.get(file, :file_type)) ->
        String.starts_with?(Map.get(file, :file_type), "video/")

      true ->
        false
    end
  end

  def original_file_name(file) do
    case file_display_name(file) do
      value when is_binary(value) -> String.slice(value, 0, @filename_title_limit)
      value -> value
    end
  end

  def display_file_name(file, config) do
    original = original_file_name(file)
    limit = max(Map.get(config, :max_filename_display_length, 30), 1)

    cond do
      original in [nil, ""] ->
        original

      String.length(original) <= limit ->
        original

      true ->
        ext = Path.extname(original)
        base = Path.rootname(original, ext)
        suffix = "…" <> ext
        keep = max(limit - String.length(suffix), 1)
        String.slice(base, 0, keep) <> suffix
    end
  end

  def file_info(file) do
    info =
      [human_file_size(file.file_size), dimensions(file)]
      |> Enum.reject(&is_nil/1)
      |> Enum.join(", ")

    if info == "" do
      file_display_name(file)
    else
      "#{file_display_name(file)} (#{info})"
    end
  end

  def file_info_details(file, config) do
    parts =
      [human_file_size(file.file_size), dimensions(file), original_file_name_detail(file, config)]
      |> Enum.reject(&is_nil/1)

    Enum.join(parts, ", ")
  end

  def file_inline_details_text(file) do
    [human_file_size(file.file_size), dimensions(file)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" , ")
  end

  def thumb_dimensions(file, config, opts \\ []) do
    op? = Keyword.get(opts, :op?, false)
    max_width = if op?, do: config.thumb_op_width, else: config.thumb_width
    max_height = if op?, do: config.thumb_op_height, else: config.thumb_height

    if deleted_file?(file) do
      nil
    else
      dimensions =
        if bundled_pdf_icon?(file, config) do
          side = min(200, min(max_width, max_height))
          {side, side}
        else
          fit_dimensions(
            Map.get(file, :image_width),
            Map.get(file, :image_height),
            max_width,
            max_height
          )
        end

      if Map.get(file, :spoiler, false) do
        scale_dimensions_to_width(
          dimensions,
          positive_integer(Map.get(config, :spoiler_thumbnail_width), 144)
        )
      else
        dimensions
      end
    end
  end

  defp positive_integer(value, _default) when is_integer(value) and value > 0, do: value
  defp positive_integer(_value, default), do: default

  def thumb_style(file, config, opts \\ []) do
    case thumb_dimensions(file, config, opts) do
      {width, height} -> "width:#{width}px;height:#{height}px"
      nil -> nil
    end
  end

  defp expandable_image?(file) do
    ext =
      file
      |> file_display_name()
      |> String.downcase()
      |> Path.extname()

    image_exts = [".jpg", ".jpeg", ".gif", ".png", ".webp"]

    cond do
      ext in [".webm", ".mp4"] -> false
      ext in image_exts -> true
      is_binary(Map.get(file, :file_type)) -> String.starts_with?(file.file_type, "image/")
      true -> false
    end
  end

  def multifile_style(file, config, opts \\ []) do
    if Keyword.get(opts, :multifile, false) do
      case fit_dimensions(
             Map.get(file, :image_width),
             Map.get(file, :image_height),
             config.thumb_width,
             config.thumb_height
           ) do
        {width, _height} -> "width:#{width + 40}px"
        nil -> nil
      end
    else
      nil
    end
  end

  def body_html(post, board, thread, config, opts \\ []) do
    EirinchanWeb.PostComponents.formatted_body_segments_html(%{
      post: post,
      board: board,
      thread: thread,
      config: config,
      own_post_ids: Keyword.get(opts, :own_post_ids, MapSet.new()),
      show_yous: Keyword.get(opts, :show_yous, false)
    })
  end

  def body_segments(post, board, thread, config, opts \\ []) do
    body = display_body(post, config) || ""

    {local, cross} =
      Keyword.get(opts, :quote_links) ||
        {Keyword.get(opts, :local_quote_hrefs) ||
           local_quote_hrefs(post, board, thread, config, Keyword.get(opts, :prefer_last_posts?, true)),
         cross_links([body], config)}

    opts = Keyword.merge(opts, local_quote_hrefs: local, cross_links: cross)

    body
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.split("\n", trim: false)
    |> Enum.map(fn line ->
      if Eirinchan.Polls.poll?(post) and Eirinchan.Polls.Command.command_line?(line) do
        EirinchanWeb.PostComponents.poll_html(%{post: post})
      else
        line |> html_escape() |> safe_to_string() |> format_body_line(board, thread, config, opts)
      end
    end)
  end

  def public_ban_message_html(post) do
    case extract_public_ban_message(post.body) do
      nil -> nil
      message -> ~s|<span class="public_ban">(#{html_escape_to_string(message)})</span>|
    end
  end

  def public_gap_warning_html(post, config) do
    if Map.get(config, :early_404_gap, false) and Map.get(post, :inactive, false) and
         is_nil(Map.get(post, :thread_id)) do
      ~s|<span class="public_ban">(This thread is inactive and will enter a gap soon.)</span>|
    end
  end

  defp display_body(post, config) do
    _config = config

    post.body
    |> Kernel.||("")
    |> strip_public_ban_message()
  end

  defp extract_public_ban_message(body) when is_binary(body) do
    case Regex.run(
           ~r/(?:<|&lt;)tinyboard ban message>(.*?)(?:<\/tinyboard>|&lt;\/tinyboard&gt;)/us,
           body,
           capture: :all_but_first
         ) do
      [message] -> String.trim(message)
      _ -> nil
    end
  end

  defp extract_public_ban_message(_body), do: nil

  defp strip_public_ban_message(body) when is_binary(body) do
    body
    |> String.replace(
      ~r/\n?(?:<|&lt;)tinyboard ban message>.*?(?:<\/tinyboard>|&lt;\/tinyboard&gt;)/us,
      ""
    )
    |> String.trim_trailing()
  end

  defp strip_public_ban_message(body), do: body

  # Compatibility wrapper for builder/test paths that still consume binary HTML.
  def body_container_html(post, board, thread, config, opts \\ []) do
    EirinchanWeb.PostComponents.body_container_html(%{
      post: post,
      board: board,
      thread: thread,
      config: config,
      op?: Keyword.get(opts, :op?, false),
      hide_fileboard: Keyword.get(opts, :hide_fileboard, false),
      own_post_ids: Keyword.get(opts, :own_post_ids, MapSet.new()),
      show_yous: Keyword.get(opts, :show_yous, false)
    })
  end

  def reply_body_container_html(post, board, thread, config, opts \\ []) do
    body_container_html(post, board, thread, config, opts)
  end

  def has_embed?(%{embed: embed}) when is_binary(embed), do: String.trim(embed) != ""
  def has_embed?(_post), do: false

  def embed_html(%{embed: embed}, config), do: embed_html(embed, config)

  def embed_html(embed, config) when is_binary(embed) do
    cond do
      embed == "" ->
        nil

      true ->
        config
        |> Map.get(:embedding, [])
        |> Enum.find_value(fn rule ->
          case normalize_embedding_rule(rule) do
            {:ok, regex, template} ->
              case Regex.run(regex, embed) do
                nil -> nil
                captures -> apply_embedding_template(template, captures, config)
              end

            :error ->
              nil
          end
        end)
    end
  end

  def embed_html(_embed, _config), do: nil

  def catalog_media_path(post, config) do
    cond do
      has_embed?(post) ->
        youtube_thumbnail(post.embed)

      bundled_pdf_icon?(post, config) ->
        pdf_icon_path(config)

      present?(post.thumb_path) ->
        post.thumb_path

      present?(post.file_path) and not deleted_file?(post) ->
        post.file_path

      deleted_file?(post) ->
        Map.get(config, :image_deleted)

      true ->
        Map.get(config, :image_no_file, Map.get(config, :image_deleted))
    end
  end

  def catalog_fullimage_path(post, _config) do
    cond do
      has_embed?(post) ->
        youtube_thumbnail(post.embed)

      present?(post.file_path) and not deleted_file?(post) ->
        post.file_path

      true ->
        nil
    end
  end

  def file_thumb_src(file, config) do
    cond do
      deleted_file?(file) ->
        Map.get(config, :image_deleted)

      bundled_pdf_icon?(file, config) ->
        pdf_icon_path(config)

      present?(file.thumb_path) ->
        file.thumb_path

      true ->
        file.file_path
    end
  end

  # Older uploads have a copy of the generic icon in their thumbnail directory.
  defp bundled_pdf_icon?(
         %{file_type: "application/pdf"} = file,
         %{file_thumb: nil, file_icons: %{".pdf" => "pdf.png"}}
       ) do
    not deleted_file?(file) and not Map.get(file, :spoiler, false)
  end

  defp bundled_pdf_icon?(_, _), do: false

  defp pdf_icon_path(config), do: String.trim_trailing(config.dir.static, "/") <> "/pdf.png?v=b9106b30"

  def deleted_file?(file) do
    Map.get(file, :file_path) == @deleted_file_sentinel
  end

  def omitted_text(summary) do
    parts =
      []
      |> maybe_add_omitted(summary.omitted_posts, "posts")
      |> maybe_add_omitted(summary.omitted_images, "image replies")

    case parts do
      [] -> nil
      values -> Enum.join(values, " and ") <> " omitted. Click reply to view."
    end
  end

  def primary_file?(_post, %PostFile{}), do: false

  def primary_file?(post, file),
    do: present?(post.file_path) and Map.get(file, :file_path) == post.file_path

  defp extra_files(%{extra_files: %Ecto.Association.NotLoaded{}}), do: []

  defp extra_files(%{extra_files: files}) when is_list(files),
    do: Enum.sort_by(files, &Map.get(&1, :position, 0))

  defp extra_files(_post), do: []

  defp renderable_file?(file), do: present?(Map.get(file, :file_path)) or deleted_file?(file)

  defp can_render_controls?(nil, _board), do: false
  defp can_render_controls?(_moderator, nil), do: false
  defp can_render_controls?(moderator, board), do: Moderation.board_access?(moderator, board)

  defp can_moderate?(nil, _board, _permission), do: false
  defp can_moderate?(_moderator, board, _permission) when is_nil(board), do: false

  defp can_moderate?(moderator, board, permission) do
    ModeratorPermissions.allowed_on_board?(moderator, board, permission)
  end

  defp body_style(post, _config, _opts \\ []) do
    cond do
      media_count(post) > 1 ->
        "clear:both"

      true ->
        nil
    end
  end

  defp control_metadata(post, board, session_token, action) do
    public_post_id = PublicIds.public_id(post)

    action_path =
      case action do
        :delete ->
          "#{board.uri}/delete/#{public_post_id}"

        :deletebyip ->
          "#{board.uri}/deletebyip/#{public_post_id}"

        :ban24 ->
          "#{board.uri}/ban24/#{public_post_id}"

        :ban ->
          "#{board.uri}/ban/#{public_post_id}"

        :bandelete ->
          "#{board.uri}/ban&delete/#{public_post_id}"

        :sticky ->
          "#{board.uri}/#{if post.sticky, do: "unsticky", else: "sticky"}/#{public_post_id}"

        :bumplock ->
          "#{board.uri}/#{if post.sage, do: "bumpunlock", else: "bumplock"}/#{public_post_id}"

        :lock ->
          "#{board.uri}/#{if post.locked, do: "unlock", else: "lock"}/#{public_post_id}"

        :move ->
          "#{board.uri}/#{if thread_op?(post), do: "move", else: "move_reply"}/#{public_post_id}"

        :cycle ->
          "#{board.uri}/#{if post.cycle, do: "uncycle", else: "cycle"}/#{public_post_id}"

        :editpost ->
          "#{board.uri}/edit/#{public_post_id}"
      end

    href = "/mod.php?/" <> action_path

    secure_href =
      case action do
        act
        when act in [:delete, :deletebyip, :ban24, :sticky, :bumplock, :lock, :cycle] ->
          token = ManageSecurity.sign_action(session_token, action_path)
          href <> "/#{token}"

        _ ->
          href
      end

    %{
      href: href,
      secure: secure_href,
      title: control_title(post, action),
      label: control_label(post, action),
      confirm: control_confirm(action)
    }
  end

  defp control_title(_post, :delete), do: "Delete"
  defp control_title(_post, :deletebyip), do: "Delete all posts by IP"
  defp control_title(_post, :ban24), do: "Ban this /24 subnet across all boards and delete files"
  defp control_title(_post, :ban), do: "Ban"
  defp control_title(_post, :bandelete), do: "Ban & Delete"

  defp control_title(post, :sticky),
    do: if(post.sticky, do: "Make thread not sticky", else: "Make thread sticky")

  defp control_title(post, :bumplock),
    do: if(post.sage, do: "Allow thread to be bumped", else: "Prevent thread from being bumped")

  defp control_title(post, :lock), do: if(post.locked, do: "Unlock thread", else: "Lock thread")

  defp control_title(post, :move),
    do:
      if(thread_op?(post),
        do: "Move thread to another board",
        else: "Move reply to another board"
      )

  defp control_title(post, :cycle),
    do: if(post.cycle, do: "Make thread not cycle", else: "Make thread cycle")

  defp control_title(_post, :editpost), do: "Edit post"

  defp control_label(_post, :delete), do: "[D]"
  defp control_label(_post, :deletebyip), do: "[D+]"
  defp control_label(_post, :ban24), do: "[B24]"
  defp control_label(_post, :ban), do: "[B]"
  defp control_label(_post, :bandelete), do: "[B&D]"
  defp control_label(post, :sticky), do: if(post.sticky, do: "[-Sticky]", else: "[Sticky]")
  defp control_label(post, :bumplock), do: if(post.sage, do: "[-Sage]", else: "[Sage]")
  defp control_label(post, :lock), do: if(post.locked, do: "[-Lock]", else: "[Lock]")
  defp control_label(_post, :move), do: "[Move]"
  defp control_label(post, :cycle), do: if(post.cycle, do: "[-Cycle]", else: "[Cycle]")
  defp control_label(_post, :editpost), do: "[Edit]"

  defp control_confirm(:delete), do: "Are you sure you want to delete this?"

  defp control_confirm(:deletebyip),
    do: "Are you sure you want to delete all posts by this IP address?"

  defp control_confirm(:ban24),
    do:
      "Are you sure you want to ban this /24 subnet across all boards and delete files from this post?"

  defp control_confirm(:sticky),
    do: "Are you sure you want to change sticky state for this thread?"

  defp control_confirm(:bumplock),
    do: "Are you sure you want to change bump lock state for this thread?"

  defp control_confirm(:lock), do: "Are you sure you want to change lock state for this thread?"
  defp control_confirm(:cycle), do: "Are you sure you want to change cycle state for this thread?"
  defp control_confirm(_action), do: ""

  defp file_control_metadata(post, file, board, session_token, :deletefile) do
    file_index = file_index(post, file)
    action_path = "#{board.uri}/deletefile/#{PublicIds.public_id(post)}/#{file_index}"
    href = "/mod.php?/" <> action_path
    token = ManageSecurity.sign_action(session_token, action_path)

    %{
      href: href,
      secure: href <> "/#{token}",
      title: "Delete file",
      label: "[F]",
      confirm: "Are you sure you want to delete this file?"
    }
  end

  defp file_control_metadata(post, file, board, session_token, :spoilerimage) do
    file_index = file_index(post, file)
    action_path = "#{board.uri}/spoiler/#{PublicIds.public_id(post)}/#{file_index}"
    href = "/mod.php?/" <> action_path
    token = ManageSecurity.sign_action(session_token, action_path)

    %{
      href: href,
      secure: href <> "/#{token}",
      title: "Spoiler file",
      label: "[S]",
      confirm: "Are you sure you want to spoiler this file?"
    }
  end

  defp maybe_add_control_entry(list, true, entry_fun) when is_function(entry_fun, 0) do
    case entry_fun.() do
      entry when is_map(entry) -> list ++ [entry]
      _ -> list
    end
  end

  defp maybe_add_control_entry(list, _condition, _entry_fun), do: list

  defp control_entry(post, board, session_token, action, kind) do
    metadata = control_metadata(post, board, session_token, action)
    Map.put(metadata, :kind, kind)
  end

  defp file_control_entry(post, file, board, session_token, action) do
    metadata = file_control_metadata(post, file, board, session_token, action)
    Map.put(metadata, :kind, :confirm)
  end

  defp thread_op?(post), do: is_nil(post.thread_id)

  defp file_count(%{file_path: nil} = post), do: length(extra_files(post))
  defp file_count(post), do: 1 + length(extra_files(post))
  defp media_count(post), do: file_count(post) + if(has_embed?(post), do: 1, else: 0)

  defp file_index(_post, %PostFile{position: position}) when is_integer(position), do: position

  defp file_index(post, file) do
    if Map.get(file, :file_path) == post.file_path, do: 0, else: 0
  end

  defp flag_path(code, config) when is_binary(code) do
    config.uri_flags
    |> normalize_flag_base_path()
    |> String.replace("%s", code)
  end

  defp flag_path(_code, _config), do: nil

  defp normalize_flag_base_path(path) when is_binary(path) do
    trimmed = String.trim(path)

    cond do
      trimmed == "" -> trimmed
      String.starts_with?(trimmed, ["/", "http://", "https://", "../", "./"]) -> trimmed
      true -> "/" <> trimmed
    end
  end

  defp maybe_add_icon(icons, true, path, title) when is_binary(path) and path != "" do
    icons ++ [%{path: path, title: title}]
  end

  defp maybe_add_icon(icons, _enabled, _path, _title), do: icons

  defp maybe_add_omitted(parts, count, label) when is_integer(count) and count > 0 do
    parts ++ ["#{count} #{label}"]
  end

  defp maybe_add_omitted(parts, _count, _label), do: parts

  defp format_body_line(line, board, thread, config, opts) do
    rendered =
      line
      |> render_plain_urls(config)
      |> render_cross_board_links(board, opts[:cross_links])
      |> render_quote_links(board, thread, config, opts)
      |> WhaleStickers.replace_line(config)
      |> render_line_formatting()
      |> render_inline_formatting()

    if quoted_line?(line) do
      ~s(<span class="quote">#{rendered}</span>)
    else
      rendered
    end
  end

  defp quoted_line?(line) when is_binary(line) do
    trimmed = String.trim_leading(line)

    String.starts_with?(trimmed, "&gt;") and
      not Regex.match?(
        ~r/^(&gt;&gt;\d+|&gt;&gt;&gt;\/[a-zA-Z0-9_]+f?(?:\/\d+)?)(?=[\s,.)?!]|$)/u,
        trimmed
      )
  end

  defp quoted_line?(_line), do: false

  defp render_plain_urls(line, %{markup_urls: false}), do: line

  defp render_plain_urls(line, config) do
    link_prefix =
      config
      |> Map.get(:link_prefix, "")
      |> to_string()

    Regex.replace(
      ~r/((?:https?:\/\/|ftp:\/\/|irc:\/\/)[^\s<>()"]+?(?:\([^\s<>()"]*?\)[^\s<>()"]*?)*)((?:\s|<|>|"|\.|\]|\!|\?|,|&#44;|&quot;)*(?:[\s<>()"]|$))/u,
      line,
      fn _match, url, trailing ->
        ~s(<a href="#{link_prefix}#{url}" rel="nofollow noopener noreferrer" target="_blank">#{url}</a>#{trailing})
      end
    )
  end

  defp render_line_formatting(line) do
    cond do
      Regex.match?(~r/^\s*&lt;.*$/u, line) ->
        ~s(<span class="quote2">#{line}</span>)

      match = Regex.run(~r/^\s*stake:(.*)$/u, line, capture: :all_but_first) ->
        ~s(<span class="rotate">#{List.first(match)}</span>)

      match = Regex.run(~r/^\s*shion:(.*)$/u, line, capture: :all_but_first) ->
        ~s(<span class="glow">#{List.first(match)}</span>)

      match = Regex.run(~r/^\s*rainbow:(.*)$/u, line, capture: :all_but_first) ->
        ~s(<span class="rainbow">#{List.first(match)}</span>)

      match = Regex.run(~r/^\s*truth:(.*)$/u, line, capture: :all_but_first) ->
        ~s(<span class="truth">#{List.first(match)}</span>)

      match = Regex.run(~r/^\s*nipah:(.*)$/u, line, capture: :all_but_first) ->
        ~s(<span class="truthblue">#{List.first(match)}</span>)

      match = Regex.run(~r/^\s*desire:(.*)$/u, line, capture: :all_but_first) ->
        ~s(<span class="truthgold">#{List.first(match)}</span>)

      match = Regex.run(~r/^\s*==(.*?)==\s*$/u, line, capture: :all_but_first) ->
        ~s(<span class="heading">#{List.first(match)}</span>)

      true ->
        line
    end
  end

  defp render_inline_formatting(line) do
    line
    |> then(&Regex.replace(~r/\*\*(.+?)\*\*/u, &1, ~s(<span class="spoiler">\\1</span>)))
    |> then(&Regex.replace(~r/(&#39;){3}(.+?)(&#39;){3}/u, &1, ~s(<strong>\\2</strong>)))
    |> then(&Regex.replace(~r/(&#39;){2}(.+?)(&#39;){2}/u, &1, ~s(<em>\\2</em>)))
  end

  defp render_quote_links(line, _board, thread, _config, opts) do
    own_post_ids = Keyword.get(opts, :own_post_ids, MapSet.new())
    show_yous = Keyword.get(opts, :show_yous, false)
    op_public_id = if thread, do: PublicIds.public_id(thread), else: nil
    current_thread_public_id = if thread, do: PublicIds.thread_public_id(thread), else: nil

    local_quote_hrefs = Keyword.get(opts, :local_quote_hrefs, %{})

    Regex.replace(@local_quote_regex, line, fn match, prefix, id, suffix ->
      post_id = String.to_integer(id)

      case Map.get(local_quote_hrefs, post_id) do
        %{href: href} ->
          annotations =
            [
              if(op_public_id == post_id, do: {:op, "(OP)"}),
              if(show_yous and MapSet.member?(own_post_ids, post_id), do: {:you, "(You)"}),
              if(
                local_cross_thread_quote?(
                  local_quote_hrefs,
                  post_id,
                  current_thread_public_id
                ),
                do: {:cross_thread, "(Cross-Thread)"}
              )
            ]
            |> render_quote_annotations()

          prefix <>
            "<a data-highlight-reply=\"#{id}\" href=\"#{href}\">&gt;&gt;#{id}</a>#{annotations}" <>
            suffix

        _ ->
          match
      end
    end)
  end

  defp render_quote_annotations(annotations) do
    markers =
      annotations
      |> Enum.reject(&is_nil/1)
      |> Enum.map_join(" ", fn {kind, label} ->
        ~s(<small data-quote-annotation="#{String.replace(to_string(kind), "_", "-")}">#{label}</small>)
      end)

    if markers == "" do
      ""
    else
      ~s( <span class="quote-annotations" data-quote-annotations>#{markers}</span>)
    end
  end

  def local_quote_hrefs(posts, %Boards.BoardRecord{} = board, config)
      when is_integer(board.id) do
    ids = posts |> Enum.flat_map(&extract_local_quote_ids(&1.body)) |> Enum.uniq()
    resolve_local_quote_hrefs(ids, board, config, true)
  end

  defp local_quote_hrefs(%{body: body}, board, thread, config, prefer_last_posts?),
    do: local_quote_hrefs(body, board, thread, config, prefer_last_posts?)

  defp local_quote_hrefs(body, %Boards.BoardRecord{} = board, thread, config, prefer_last_posts?)
       when is_binary(body) do
    ids = extract_local_quote_ids(body)

    cond do
      ids == [] ->
        %{}

      is_integer(board.id) ->
        resolve_local_quote_hrefs(ids, board, config, prefer_last_posts?)

      match?(%Post{}, thread) ->
        current_thread_href = ThreadPaths.thread_path(board, thread, config)
        current_thread_public_id = PublicIds.thread_public_id(thread)

        Map.new(ids, fn id ->
          {id,
           %{href: current_thread_href <> "##{id}", thread_public_id: current_thread_public_id}}
        end)

      true ->
        %{}
    end
  end

  defp local_quote_hrefs(_body, _board, _thread, _config, _prefer_last_posts?), do: %{}

  defp resolve_local_quote_hrefs(ids, board, config, prefer_last_posts?) do
    quoted_posts = Posts.public_posts_map(board, ids)

    tail_reply_ids =
      if prefer_last_posts?,
        do: local_quote_tail_reply_ids(board, Map.values(quoted_posts), config),
        else: %{}

    Map.new(quoted_posts, fn {public_id, post} ->
      {public_id, local_quote_ref(board, post, config, tail_reply_ids)}
    end)
  end

  defp extract_local_quote_ids(body) when is_binary(body) do
    @raw_local_quote_regex
    |> Regex.scan(body, capture: :all_but_first)
    |> Enum.map(fn [_prefix, id, _suffix] -> String.to_integer(id) end)
    |> Enum.uniq()
  end

  defp extract_local_quote_ids(_body), do: []

  defp local_quote_ref(%Boards.BoardRecord{} = board, %Post{thread_id: nil} = post, config) do
    %{
      href:
        ThreadPaths.preferred_thread_path(board, post, config,
          reply_count: post.cached_reply_count || 0
        ) <> "##{PublicIds.public_id(post)}",
      thread_public_id: PublicIds.public_id(post)
    }
  end

  defp local_quote_ref(
         %Boards.BoardRecord{} = board,
         %Post{thread_id: nil} = post,
         config,
         _tail_reply_ids
       ) do
    local_quote_ref(board, post, config)
  end

  defp local_quote_ref(%Boards.BoardRecord{} = board, %Post{} = post, config, tail_reply_ids) do
    thread =
      case post.thread do
        %Post{} = thread -> thread
        _ -> post
      end

    use_noko50 =
      local_quote_reply_uses_noko50?(post, thread, config, tail_reply_ids)

    %{
      href:
        ThreadPaths.thread_path(board, thread, config, noko50: use_noko50) <>
          "##{PublicIds.public_id(post)}",
      thread_public_id: PublicIds.public_id(thread)
    }
  end

  defp local_quote_tail_reply_ids(%Boards.BoardRecord{} = board, posts, config) do
    thread_ids =
      posts
      |> Enum.flat_map(fn
        %Post{thread: %Post{id: id, cached_reply_count: reply_count}}
        when is_integer(id) and is_integer(reply_count) and reply_count >= config.noko50_min ->
          [id]

        _ ->
          []
      end)
      |> Enum.uniq()

    Posts.tail_reply_public_ids_map(board, thread_ids, config.noko50_count)
  end

  defp local_quote_reply_uses_noko50?(%Post{} = post, %Post{} = thread, config, tail_reply_ids) do
    reply_count = thread.cached_reply_count || 0

    reply_count >= config.noko50_min and
      Map.get(tail_reply_ids, thread.id, MapSet.new())
      |> MapSet.member?(PublicIds.public_id(post))
  end

  defp local_cross_thread_quote?(quote_hrefs, post_id, current_thread_public_id) do
    case Map.get(quote_hrefs, post_id) do
      %{thread_public_id: thread_public_id}
      when is_integer(thread_public_id) and is_integer(current_thread_public_id) ->
        thread_public_id != current_thread_public_id

      _ ->
        false
    end
  end

  def quote_links(posts, board, config) do
    bodies = Enum.map(posts, &(display_body(&1, config) || ""))
    {local_quote_hrefs(posts, board, config), cross_links(bodies, config)}
  end

  defp cross_links(bodies, config) do
    candidates = Enum.filter(bodies, &String.contains?(&1, ">>>/"))

    if candidates != [] do
      pattern = Map.get(config, :board_regex, "[a-zA-Z0-9_]+")
      regex = Regex.compile!("&gt;&gt;&gt;/((?:#{pattern})f?)/(\\d+)?", "u")

      pairs =
        for body <- candidates,
            [uri, id] <- Regex.scan(regex, html_escape_to_string(body), capture: :all_but_first),
            id != "",
            do: {uri, id}

      links =
        for {uri, id, parent_id, parent_slug, slug} <- Posts.cross_quote_targets(pairs), into: %{} do
          thread_slug = if parent_id, do: parent_slug, else: slug
          path = ThreadPaths.thread_path_from_public_id(uri, parent_id || id, thread_slug, config)
          {{uri, Integer.to_string(id)}, path <> "##{id}"}
        end

      {regex, links}
    end
  end

  defp render_cross_board_links(line, _board, nil), do: line
  defp render_cross_board_links(line, board, {regex, links}) do
    Regex.replace(regex, line, fn _match, board_uri, post_id ->
      if post_id in [nil, ""] do
        ~s(<a href="/#{board_uri}/index.html">&gt;&gt;&gt;/#{board_uri}/</a>)
      else
        href = Map.get(links, {board_uri, post_id}, "/#{board_uri}/res/#{post_id}.html##{post_id}")

        attrs =
          if board_uri == board.uri do
            ~s( data-highlight-reply="#{post_id}")
          else
            ""
          end

        ~s(<a#{attrs} href="#{href}">&gt;&gt;&gt;/#{board_uri}/#{post_id}</a>)
      end
    end)
  end

  defp relative_timestamp_string(%DateTime{} = inserted_at) do
    current_time = DateTime.utc_now() |> DateTime.to_unix(:millisecond)
    post_time = DateTime.to_unix(inserted_at, :millisecond)
    elapsed = max(current_time - post_time, 0)

    ms_per_minute = 60 * 1000
    ms_per_hour = ms_per_minute * 60
    ms_per_day = ms_per_hour * 24
    ms_per_month = ms_per_day * 30
    ms_per_year = ms_per_day * 365

    cond do
      elapsed < ms_per_minute ->
        "Just now"

      elapsed < ms_per_hour ->
        amount = round(elapsed / ms_per_minute)
        "#{amount} #{pluralize(amount, "minute")} ago"

      elapsed < ms_per_day ->
        amount = round(elapsed / ms_per_hour)
        "#{amount} #{pluralize(amount, "hour")} ago"

      elapsed < ms_per_month ->
        amount = round(elapsed / ms_per_day)
        "#{amount} #{pluralize(amount, "day")} ago"

      elapsed < ms_per_year ->
        amount = round(elapsed / ms_per_month)
        "#{amount} #{pluralize(amount, "month")} ago"

      true ->
        amount = round(elapsed / ms_per_year)
        "#{amount} #{pluralize(amount, "year")} ago"
    end
  end

  defp pluralize(1, unit), do: unit
  defp pluralize(_count, unit), do: unit <> "s"

  defp display_datetime(%DateTime{} = inserted_at, config) do
    case Map.get(config, :viewer_timezone_offset_minutes) do
      offset_minutes when is_integer(offset_minutes) ->
        DateTime.add(inserted_at, offset_minutes * 60, :second)

      _ ->
        timezone = Map.get(config, :viewer_timezone) || Map.get(config, :timezone, "UTC")

        case DateTime.shift_zone(inserted_at, timezone) do
          {:ok, shifted} -> shifted
          _ -> inserted_at
        end
    end
  end

  defp normalize_embedding_rule([pattern, html]) when is_binary(html),
    do: compile_embedding_regex(pattern, html)

  defp normalize_embedding_rule(%{"pattern" => pattern, "html" => html}),
    do: compile_embedding_regex(pattern, html)

  defp normalize_embedding_rule(%{pattern: pattern, html: html}),
    do: compile_embedding_regex(pattern, html)

  defp normalize_embedding_rule(_rule), do: :error

  defp compile_embedding_regex(%Regex{} = regex, html), do: {:ok, regex, html}

  defp compile_embedding_regex(pattern, html) when is_binary(pattern) and is_binary(html) do
    case Regex.run(~r{\A/(.*)/([a-z]*)\z}s, pattern, capture: :all_but_first) do
      [source, modifiers] ->
        case Regex.compile(source, regex_options(modifiers)) do
          {:ok, regex} -> {:ok, regex, html}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp compile_embedding_regex(_pattern, _html), do: :error

  defp regex_options(modifiers) do
    modifiers
    |> String.graphemes()
    |> Enum.reduce("", fn
      "i", acc -> acc <> "i"
      "m", acc -> acc <> "m"
      "s", acc -> acc <> "s"
      "u", acc -> acc <> "u"
      _, acc -> acc
    end)
  end

  defp apply_embedding_template(template, captures, config) do
    rendered =
      captures
      |> Enum.with_index()
      |> Enum.reduce(template, fn {value, index}, acc ->
        escaped =
          value
          |> Kernel.||("")
          |> html_escape()
          |> safe_to_string()

        String.replace(acc, "$#{index}", escaped)
      end)

    rendered
    |> String.replace("%%tb_width%%", to_string(Map.get(config, :embed_width, 300)))
    |> String.replace("%%tb_height%%", to_string(Map.get(config, :embed_height, 246)))
    |> HtmlSanitizer.sanitize_fragment()
  end

  defp youtube_thumbnail(embed) do
    case Regex.run(
           ~r/^https?:\/\/(\w+\.)?(?:youtube\.com\/watch\?v=|youtu\.be\/)([a-zA-Z0-9\-_]{10,11})(&.+)?$/i,
           embed
         ) do
      [_, _prefix, video_id | _rest] -> "https://img.youtube.com/vi/#{video_id}/0.jpg"
      _ -> nil
    end
  end

  defp html_escape_to_string(value) do
    value
    |> to_string()
    |> html_escape()
    |> safe_to_string()
  end

  defp human_file_size(size) when is_integer(size) and size >= 1_073_741_824 do
    "#{Float.round(size / 1_073_741_824, 1)} GB"
  end

  defp human_file_size(size) when is_integer(size) and size >= 1_048_576 do
    "#{Float.round(size / 1_048_576, 2)} MB"
  end

  defp human_file_size(size) when is_integer(size) and size >= 1024 do
    "#{Float.round(size / 1024, 1)} KB"
  end

  defp human_file_size(size) when is_integer(size) and size >= 0, do: "#{size} B"
  defp human_file_size(_size), do: nil

  defp blank_fragment?(nil), do: true
  defp blank_fragment?(""), do: true
  defp blank_fragment?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_fragment?(_value), do: false

  defp dimensions(%{image_width: width, image_height: height})
       when is_integer(width) and is_integer(height),
       do: "#{width}x#{height}"

  defp dimensions(_file), do: nil

  defp original_file_name_detail(file, config) do
    original = original_file_name(file)
    stored = stored_file_name(file)
    limit = max(Map.get(config, :max_filename_display_length, 30), 1)

    cond do
      original in [nil, "", stored] ->
        nil

      String.length(original) > limit ->
        String.slice(original, 0, limit) <> "..."

      true ->
        original
    end
  end

  defp fit_dimensions(width, height, max_width, max_height)
       when is_integer(width) and width > 0 and is_integer(height) and height > 0 and
              is_integer(max_width) and max_width > 0 and is_integer(max_height) and
              max_height > 0 do
    scale = min(max_width / width, max_height / height)
    scale = min(scale, 1.0)
    {max(trunc(Float.floor(width * scale)), 1), max(trunc(Float.floor(height * scale)), 1)}
  end

  defp fit_dimensions(_width, _height, _max_width, _max_height), do: nil

  defp scale_dimensions_to_width({width, height}, target_width)
       when is_integer(width) and width > 0 and is_integer(height) and height > 0 do
    {target_width, max(round(height * target_width / width), 1)}
  end

  defp scale_dimensions_to_width(nil, _target_width), do: nil

  defp normalize_string(nil), do: nil
  defp normalize_string(value) when is_binary(value), do: String.trim(value)

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(value), do: not is_nil(value)
end
