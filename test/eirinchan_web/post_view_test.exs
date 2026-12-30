defmodule EirinchanWeb.PostViewTest do
  use ExUnit.Case, async: true
  require Phoenix.LiveViewTest

  alias Eirinchan.Boards.BoardRecord
  alias Eirinchan.Posts.Post
  alias Eirinchan.Runtime.Config
  alias EirinchanWeb.PostComponents
  alias EirinchanWeb.PostView

  test "PDFs use the bundled square icon even with old generic thumbnails" do
    config = Config.compose()

    file = %Post{
      file_type: "application/pdf",
      file_path: "/b/src/book.pdf",
      thumb_path: "/b/thumb/old.png"
    }

    assert PostView.file_thumb_src(file, config) == "/static/pdf.png?v=b9106b30"
    assert PostView.catalog_media_path(file, config) == "/static/pdf.png?v=b9106b30"
    assert PostView.thumb_dimensions(file, config) == {200, 200}
    assert PostView.thumb_dimensions(file, config, op?: true) == {200, 200}

    assert PostView.thumb_dimensions(file, %{config | thumb_width: 180, thumb_height: 120}) ==
             {120, 120}

    assert PostView.file_thumb_src(%{file | spoiler: true}, config) == file.thumb_path
    custom = put_in(config, [:file_icons, ".pdf"], "custom.png")
    assert PostView.file_thumb_src(file, custom) == file.thumb_path
    assert PostView.file_thumb_src(%{file | file_type: "audio/mpeg"}, config) == file.thumb_path
  end

  test "index and catalog pagination share accessible previous, page, and next controls" do
    pages = Enum.map(1..3, &%{num: &1, link: "/page/#{&1}"})
    page_data = %{page: 2, total_pages: 3, pages: pages}

    index_html =
      PostComponents.board_pages_html(%{
        page_data: page_data,
        board_uri: "bant",
        config: Config.compose()
      })

    catalog_html = PostComponents.catalog_pages_html(%{page_data: page_data})

    for html <- [index_html, catalog_html] do
      assert html =~ ~s(rel="prev" href="/page/1")
      assert html =~ ~s(aria-current="page">2</a>)
      assert html =~ ~s(rel="next" href="/page/3")
      refute html =~ "<form"
    end

    assert index_html =~ ~s(href="/bant/catalog.html")
    refute catalog_html =~ ~s(href="/bant/catalog.html")
  end

  test "pagination compacts large ranges without hiding the current or boundary pages" do
    pages = Enum.map(1..20, &%{num: &1, link: "/page/#{&1}"})

    html =
      PostComponents.catalog_pages_html(%{
        page_data: %{page: 10, total_pages: 20, pages: pages}
      })

    assert html =~ ~s(href="/page/1")
    assert html =~ ~s(aria-current="page">10</a>)
    assert html =~ ~s(href="/page/20")
    assert length(Regex.scan(~r/class="pagination-ellipsis"/, html)) == 2
    refute html =~ ~s(href="/page/5")
  end

  test "template_assigns exposes the compatibility contract" do
    board = %BoardRecord{uri: "files", title: "Files"}
    post = %Post{id: 10, subject: "Upload thread"}
    config = Config.compose()

    assigns = PostView.template_assigns(board, post, config)

    assert assigns.board == board
    assert assigns.board_title == "Files"
    assert assigns.post == post
    assert assigns.config == config
  end

  test "public reply fragment versions do not expose hidden credential or IP inputs" do
    context = %{stamp: "stable-render-context", visible_ip?: false}

    post = %Post{
      id: 10,
      public_id: 20,
      body: "Visible body",
      password: "hidden-delete-hash",
      ip_subnet: "192.0.2.10",
      proxy: "hidden-proxy-signal"
    }

    hidden_fields_changed = %{
      post
      | password: "different-delete-hash",
        ip_subnet: "192.0.2.11",
        proxy: "different-proxy-signal"
    }

    assert PostView.post_fragment_version(post, %{}, context) ==
             PostView.post_fragment_version(hidden_fields_changed, %{}, context)

    refute PostView.post_fragment_version(post, %{}, context) ==
             PostView.post_fragment_version(%{post | body: "Different body"}, %{}, context)

    ip_visible_context = %{context | visible_ip?: true}

    refute PostView.post_fragment_version(post, %{}, ip_visible_context) ==
             PostView.post_fragment_version(hidden_fields_changed, %{}, ip_visible_context)
  end

  test "name_html wraps the name in a mailto link when email is present" do
    config = Config.compose()
    post = %Post{name: "Anonymous", email: "sage"}

    assert PostView.name_html(post, config) =~ ~s(<a class="email" href="mailto:sage">)
    assert PostView.name_html(post, config) =~ ~s(<span class="name">Anonymous</span>)
  end

  test "name_html respects hide_sage and hide_email" do
    post = %Post{name: "Anonymous", email: "sage"}

    assert PostView.name_html(post, Map.put(Config.compose(), :hide_sage, true)) ==
             ~s(<span class="name">Anonymous</span>)

    assert PostView.name_html(post, Map.put(Config.compose(), :hide_email, true)) ==
             ~s(<span class="name">Anonymous</span>)

    polite_sage_post = %Post{name: "Anonymous", email: "polite sage"}

    assert PostView.name_html(polite_sage_post, Map.put(Config.compose(), :hide_sage, true)) ==
             ~s(<span class="name">Anonymous</span>)
  end

  test "short replies keep wrapped layout beside media" do
    config = Config.compose()

    post = %Post{
      thread_id: 1,
      body: "short reply",
      file_path: "/bant/src/example.jpg",
      thumb_path: "/bant/thumb/example.jpg",
      image_width: 2200,
      image_height: 1700,
      file_name: "example.jpg",
      file_type: "image/jpeg",
      file_md5: "abc"
    }

    html = PostView.reply_body_container_html(post, %BoardRecord{uri: "bant"}, post, config)

    refute html =~ ~s(clear:left)
  end

  test "body_html normalizes windows line endings before inserting br tags" do
    config = Config.compose()
    post = %Post{body: "a\r\nb\r\nc"}

    html = PostView.body_html(post, %BoardRecord{uri: "bant"}, post, config)

    assert html == "a<br/>b<br/>c"
  end

  test "body_html renders configured whale stickers" do
    config = Config.compose()
    post = %Post{body: ":gojo:waow"}

    html = PostView.body_html(post, %BoardRecord{uri: "bant"}, post, config)

    assert html =~
             ~s(<img src="/whalestickers/gojo.png" alt=":gojo:" title=":gojo:" width="128" height="130" loading="eager" decoding="async">waow)
  end

  test "flags and navigation images reserve their layout before loading" do
    config = Config.compose(%{display_flags: true})
    board = %BoardRecord{uri: "bant", title: "Bant"}

    post = %Post{
      flag_codes: ["country"],
      flag_alts: ["Country"],
      inserted_at: ~N[2026-03-31 12:00:00]
    }

    identity_html =
      PostComponents.post_identity_html(%{post: post, config: config, board: board})

    assert identity_html =~ ~s(width="16")
    assert identity_html =~ ~s(height="11")
    assert identity_html =~ ~s(loading="eager")
    assert identity_html =~ ~s(decoding="async")
    assert identity_html =~ ~s(data-flag-code="country")

    navigation_html =
      Phoenix.LiveViewTest.render_component(&PostComponents.nav_arrows/1, %{})

    assert navigation_html =~ ~s(src="/reisen_up.png")
    assert navigation_html =~ ~s(src="/tewi_down.png")
    assert length(Regex.scan(~r/width="30"/, navigation_html)) == 2
    assert length(Regex.scan(~r/height="80"/, navigation_html)) == 2
    assert length(Regex.scan(~r/loading="eager"/, navigation_html)) == 2
    assert length(Regex.scan(~r/decoding="async"/, navigation_html)) == 2
    assert length(Regex.scan(~r/fetchpriority="high"/, navigation_html)) == 2
  end

  test "country flags expose the server search aliases to browser filters" do
    config = Config.compose(%{display_flags: true})
    board = %BoardRecord{uri: "bant", title: "Bant"}

    post = %Post{
      flag_codes: ["tr"],
      flag_alts: ["Türkiye"],
      inserted_at: ~N[2026-03-31 12:00:00]
    }

    html = PostComponents.post_identity_html(%{post: post, config: config, board: board})
    {:ok, fragment} = Floki.parse_fragment(html)
    [aliases_json] = Floki.attribute(fragment, "img.flag", "data-flag-aliases")
    [filter_label] = Floki.attribute(fragment, "img.flag", "data-flag-filter-label")

    assert Jason.decode!(aliases_json) == [
             "tr",
             "tur",
             "Turkey",
             "Türkiye",
             "Republic of Türkiye"
           ]

    assert filter_label == "Turkey"
  end

  test "body_html renders inactive OP gap warnings with the public ban styling" do
    config = Config.compose(%{early_404_gap: true})
    post = %Post{body: "waow", inactive: true, thread_id: nil}

    html = PostView.body_html(post, %BoardRecord{uri: "bant"}, post, config)

    assert html ==
             ~s|waow<span class="public_ban">(This thread is inactive and will enter a gap soon.)</span>|
  end

  test "body_html renders public ban messages like vichan and strips the hidden tag from body text" do
    config = Config.compose()
    post = %Post{body: "waow\n<tinyboard ban message>USER WAS BANNED FOR THIS POST</tinyboard>"}

    html = PostView.body_html(post, %BoardRecord{uri: "bant"}, post, config)

    assert html == ~s|waow<span class="public_ban">(USER WAS BANNED FOR THIS POST)</span>|
  end

  test "poster ids render in post identity and stay thread-local" do
    config =
      Config.compose(%{
        poster_ids: true,
        poster_id_length: 5,
        secure_trip_salt: "poster-id-test-salt"
      })

    board = %BoardRecord{uri: "bant", title: "Bant"}

    op = %Post{
      id: 100,
      thread_id: nil,
      poster_id: Eirinchan.PosterIds.build_label("198.51.100.0/24", 100, config),
      inserted_at: ~N[2026-03-31 12:00:00]
    }

    reply_same_thread = %Post{
      id: 101,
      thread_id: 100,
      poster_id: Eirinchan.PosterIds.build_label("198.51.100.0/24", 100, config),
      inserted_at: ~N[2026-03-31 12:01:00]
    }

    reply_other_thread = %Post{
      id: 102,
      thread_id: 200,
      poster_id: Eirinchan.PosterIds.build_label("198.51.100.0/24", 200, config),
      inserted_at: ~N[2026-03-31 12:02:00]
    }

    op_id = PostView.poster_id(op, config)
    same_thread_id = PostView.poster_id(reply_same_thread, config)
    other_thread_id = PostView.poster_id(reply_other_thread, config)

    assert op_id == "8d634"
    assert op_id == same_thread_id
    assert other_thread_id == "iqmka"
    assert other_thread_id != same_thread_id
    assert String.length(op_id) == 5

    html =
      PostComponents.post_identity_html(%{
        post: reply_same_thread,
        config: config,
        board: board
      })

    badge = PostView.poster_identity_badge(reply_same_thread, config)

    assert badge.kind == :standard
    assert badge.class == "poster_id standard_poster_id"
    assert badge.style =~ "background-color:"
    assert badge.style =~ "border-radius: 6px;"
    assert html =~ ~s(class="poster_id standard_poster_id")
    assert html =~ ~s(data-poster-id="#{same_thread_id}")
    assert html =~ ~s(role="button")
    assert html =~ ~s(tabindex="0")
    assert html =~ ~s(aria-pressed="false")
    assert html =~ same_thread_id
  end

  test "poster ids render from persisted poster_id when ip_subnet is absent" do
    config = Config.compose(%{poster_ids: true})
    board = %BoardRecord{uri: "bant", title: "Bant"}
    post = %Post{id: 100, thread_id: nil, ip_subnet: nil, poster_id: "abcde"}

    assert PostView.poster_id(post, config) == "abcde"

    html =
      PostComponents.post_identity_html(%{
        post: post,
        config: config,
        board: board
      })

    badge = PostView.poster_identity_badge(post, config)

    assert badge.kind == :standard
    assert badge.class == "poster_id standard_poster_id"
    assert badge.style =~ "background-color:"
    assert html =~ ~s(class="poster_id standard_poster_id")
    assert html =~ "abcde"
  end

  test "april fools teams replace poster ids with styled team badges" do
    config = Config.compose(%{april_fools_teams: true})
    board = %BoardRecord{uri: "bant", title: "Bant"}

    post = %Post{
      id: 100,
      thread_id: nil,
      team: 2,
      ip_subnet: "198.51.100.0/24",
      inserted_at: ~N[2026-03-31 12:00:00]
    }

    badge = PostView.poster_identity_badge(post, config)
    html = PostComponents.post_identity_html(%{post: post, config: config, board: board})

    assert PostView.poster_id(post, config) == "Judaism ✡"
    assert badge.kind == :april_fools
    assert badge.label == "Judaism ✡"
    assert badge.class == "poster_id april_fools_team"
    assert badge.style =~ "#000080"
    assert html =~ ~s(class="poster_id april_fools_team")
    refute html =~ "data-poster-id"
    refute html =~ ~s(role="button")
    refute html =~ ~s(tabindex="0")
    refute html =~ "aria-pressed"
    assert html =~ "Judaism ✡"
  end

  test "catalog threads with no file use the dedicated no-file image" do
    config = Config.compose()
    post = %Post{id: 100, thread_id: nil, file_path: nil, thumb_path: nil, embed: nil}

    assert PostView.catalog_media_path(post, config) == "/static/no_file.png"
  end

  test "catalog deleted files still use the deleted image" do
    config = Config.compose()
    post = %Post{id: 100, thread_id: nil, file_path: "deleted", thumb_path: nil, embed: nil}

    assert PostView.catalog_media_path(post, config) == "/static/deleted.png"
  end

  test "swf files render as non-image file links for the ruffle expander" do
    config = Config.compose()

    file = %{
      file_name: "flash movie.swf",
      file_path: "/bant/src/123.swf",
      thumb_path: "/bant/thumb/123s.png",
      file_size: 1234,
      file_type: "application/x-shockwave-flash",
      image_width: nil,
      image_height: nil,
      spoiler: false
    }

    html =
      PostComponents.file_image_html(%{
        file: file,
        config: config,
        op?: false
      })

    assert PostView.file_link_class(file) == "file"
    assert html =~ ~s(href="/bant/src/123.swf")
    assert html =~ ~s(class="file")
    assert html =~ ~s(src="/bant/thumb/123s.png")
    refute html =~ "data-inline-expandable"
  end

  test "body_html marks owned quote targets server-side" do
    config = Config.compose()
    post = %Post{body: ">>123"}

    html =
      PostView.body_html(post, %BoardRecord{uri: "bant"}, %Post{id: 1}, config,
        own_post_ids: MapSet.new([123]),
        show_yous: true
      )

    assert html =~ ~s|data-quote-annotation="you">(You)</small>|
  end

  test "plain lines stay escaped beside markup, links and indented commands" do
    post = %Post{
      body: "plain & 'quoted' text\n  truth:**red**\nmid <tag>\nhttps://example.org/\n>green"
    }

    html = PostView.body_html(post, %BoardRecord{uri: "bant"}, post, Config.compose())

    assert html =~ "plain &amp; &#39;quoted&#39; text"
    assert html =~ ~s(<span class="truth"><span class="spoiler">red</span></span>)
    assert html =~ "mid &lt;tag&gt;"
    assert html =~ ~s(href="https://example.org/")
    assert html =~ ~s(<span class="quote">&gt;green</span>)
  end

  test "body_html renders vichan-style inline and line formatting" do
    config = Config.compose()

    post = %Post{
      body:
        "**spoiler**\n''italic''\n'''bold'''\n==Heading==\n<truth\ntruth:red\nnipah:blue\ndesire:gold\nstake:spin\nshion:glow\nrainbow:waow"
    }

    html = PostView.body_html(post, %BoardRecord{uri: "bant"}, post, config)

    assert html =~ ~s(<span class="spoiler">spoiler</span>)
    assert html =~ ~s(<em>italic</em>)
    assert html =~ ~s(<strong>bold</strong>)
    assert html =~ ~s(<span class="heading">Heading</span>)
    assert html =~ ~s(<span class="quote2">&lt;truth</span>)
    assert html =~ ~s(<span class="truth">red</span>)
    assert html =~ ~s(<span class="truthblue">blue</span>)
    assert html =~ ~s(<span class="truthgold">gold</span>)
    assert html =~ ~s(<span class="rotate">spin</span>)
    assert html =~ ~s(<span class="glow">glow</span>)
    assert html =~ ~s(<span class="rainbow">waow</span>)
  end

  test "body_html keeps malformed multi-arrow quote lines green" do
    config = Config.compose()

    html =
      PostView.body_html(
        %Post{body: ">>whale\n>>>>whale\n>>123"},
        %BoardRecord{uri: "bant"},
        %Post{id: 1},
        config
      )

    assert html =~ ~s(<span class="quote">&gt;&gt;whale</span>)
    assert html =~ ~s(<span class="quote">&gt;&gt;&gt;&gt;whale</span>)
    assert length(Regex.scan(~r/<span class="quote">/u, html)) == 2
  end

  test "backlinks_html renders existing backlinks server-side" do
    post = %Post{id: 670}

    html = PostView.backlinks_html(post, %{670 => [671, 672]})

    assert html =~ ~s(<span class="mentioned">)
    assert html =~ ~s(class="mentioned-671")
    assert html =~ ~s(href="#671")
    assert html =~ ~s(class="mentioned-672")
  end

  test "post_number_links_html explicitly returns citeReply result" do
    html =
      PostView.post_number_links_html(670, "/bant/res/668.html#670", "/bant/res/668.html#q670")

    assert html =~ ~s(data-cite-reply="670")
    assert html =~ ~s(data-cite-mode="inline")
  end

  test "post_number_links_html can use vichan navigation mode" do
    html =
      PostView.post_number_links_html(
        670,
        "/bant/res/668.html#670",
        "/bant/res/668.html#q670",
        ["data-quote-to": 670],
        :navigate
      )

    assert html =~ ~s(data-cite-reply="670")
    assert html =~ ~s(data-cite-mode="navigate")
    refute html =~ "onclick="
  end

  test "file_image_html emits fitted intrinsic thumbnail dimensions" do
    config = Config.compose()

    file = %{
      file_name: "example.jpg",
      file_path: "/bant/src/example.jpg",
      thumb_path: "/bant/thumb/example.jpg",
      image_width: 640,
      image_height: 480
    }

    html = PostView.file_image_html(file, config)

    assert PostView.thumb_dimensions(file, config) == {208, 156}
    assert html =~ ~s(width="208")
    assert html =~ ~s(height="156")
    assert html =~ ~s(style="width:208px;height:156px")
  end

  test "all post thumbnails load eagerly with their intrinsic dimensions reserved" do
    config = Config.compose()

    file = %{
      file_name: "example.jpg",
      file_path: "/bant/src/example.jpg",
      thumb_path: "/bant/thumb/example.jpg",
      image_width: 640,
      image_height: 480
    }

    op_html =
      PostComponents.file_image_html(%{
        file: file,
        config: config,
        op?: true
      })

    reply_html =
      PostComponents.file_image_html(%{
        file: file,
        config: config,
        op?: false
      })

    assert op_html =~ ~s(loading="eager")
    assert reply_html =~ ~s(loading="eager")
  end

  test "file_image_html uses blurred spoiler class on the normal thumbnail" do
    config = Config.compose()

    file = %{
      file_name: "example.jpg",
      file_path: "/bant/src/example.jpg",
      thumb_path: "/bant/thumb/example.jpg",
      image_width: 640,
      image_height: 480,
      spoiler: true
    }

    html = PostView.file_image_html(file, config)

    assert html =~ ~s(class="post-image spoiler-image")
    assert html =~ ~s(src="/bant/thumb/example.jpg")
    assert PostView.thumb_dimensions(file, config) == {144, 108}
    assert html =~ ~s(width="144")
    assert html =~ ~s(height="108")
    assert html =~ ~s(style="width:144px;height:108px")

    stylesheet =
      :eirinchan
      |> Application.app_dir("priv/static/stylesheets/style.css")
      |> File.read!()

    assert stylesheet =~ ".spoiler-image{filter:blur(3px)}"
  end

  test "file_image_html pre-renders the full image shell for expandable images" do
    config = Config.compose()

    file = %{
      file_name: "example.jpg",
      file_path: "/bant/src/example.jpg",
      thumb_path: "/bant/thumb/example.jpg",
      image_width: 640,
      image_height: 480
    }

    html = PostView.file_image_html(file, config)

    assert html =~ ~s(class="full-image")
    assert html =~ ~s(data-full-image-src="/bant/src/example.jpg")
  end

  test "file_image_html does not pre-render the full image shell for videos" do
    config = Config.compose()

    file = %{
      file_name: "example.mp4",
      file_path: "/bant/src/example.mp4",
      thumb_path: "/bant/thumb/example.jpg",
      file_type: "video/mp4",
      image_width: 640,
      image_height: 480
    }

    html = PostView.file_image_html(file, config)

    refute html =~ ~s(class="full-image")
    assert html =~ ~s(data-video-file="true")
  end

  test "embed_html rejects raw html payloads" do
    config = Config.compose()

    assert PostView.embed_html("<script>alert(1)</script>", config) == nil
  end

  test "embed_html drops executable configured templates" do
    config = %{
      Config.compose()
      | embedding: [[~r/^x:(.+)$/i, "<iframe src=\"https://example.test/embed/$1\"></iframe>"]]
    }

    html = PostView.embed_html(~s|x:\"><script>alert(1)</script>|, config)

    assert html == ""
    refute html =~ "<iframe"
    refute html =~ "<script"
  end

  test "embed_html sanitizes static script markup in configured templates" do
    config = %{
      Config.compose()
      | embedding: [
          [
            ~r/^x:(.+)$/i,
            "<div class=\"video-container\"><script>alert(1)</script><b>$1</b></div>"
          ]
        ]
    }

    html = PostView.embed_html("x:safe", config)

    assert html =~ ~s|<div class="video-container"><b>safe</b></div>|
    refute html =~ "<script"
  end

  test "YouTube embed keeps the bounded thumbnail and player video id" do
    html = PostView.embed_html("https://youtu.be/dQw4w9WgXcQ", Config.compose())

    assert html =~ ~s(data-video="dQw4w9WgXcQ")
    assert html =~ ~s(width="208")
    assert html =~ ~s(height="156")
    assert html =~ ~s(src="https://img.youtube.com/vi/dQw4w9WgXcQ/0.jpg")
  end

  test "file_inline_details_text uses the inline file format" do
    file = %{file_size: 3481, image_width: 979, image_height: 199}

    assert PostView.file_inline_details_text(file) == "3.4 KB , 979x199"
  end

  test "site_footer renders configured footer entries" do
    html =
      Phoenix.LiveViewTest.render_component(&PostComponents.site_footer/1,
        entries: ["Line one", "Line two"]
      )

    assert html =~ "Line one"
    assert html =~ "Line two"
  end

  test "file_selector_shell renders the functional dropzone without waiting for JavaScript" do
    html =
      Phoenix.LiveViewTest.render_component(&PostComponents.file_selector_shell/1,
        input_name: "file",
        input_id: "upload_file",
        multiple: false,
        upload_by_url_enabled: false
      )

    refute html =~ ~s(data-native-upload)
    assert html =~ ~r/<input[^>]+data-upload-file[^>]*>/
    refute html =~ ~r/<input[^>]+data-upload-file[^>]+hidden/
    assert html =~ ~r/<div[^>]+data-file-selector-shell/
    refute html =~ ~r/<div[^>]+data-file-selector-shell[^>]+hidden/
    assert html =~ ~r/<label[^>]+file-hint[^>]*>.*data-upload-file/s
  end
end

defmodule EirinchanWeb.PostViewQuoteTest do
  use Eirinchan.DataCase, async: true

  alias Eirinchan.Posts.PublicIds
  alias Eirinchan.Runtime.Config
  alias Eirinchan.ThreadPaths
  alias EirinchanWeb.PostView

  test "body_html resolves local cross-thread quote links to the cited thread" do
    board = board_fixture(%{config_overrides: %{slugify: true}})
    target_thread = thread_fixture(board, %{subject: "Cross target thread"})
    target_reply = reply_fixture(board, target_thread, %{body: "Target reply"})
    current_thread = thread_fixture(board, %{subject: "Current thread"})

    html =
      PostView.body_html(
        %Eirinchan.Posts.Post{body: ">>#{PublicIds.public_id(target_reply)}"},
        board,
        current_thread,
        Config.compose(nil, %{}, board.config_overrides)
      )

    expected_href =
      ThreadPaths.thread_path(
        board,
        target_thread,
        Config.compose(nil, %{}, board.config_overrides)
      ) <>
        "##{PublicIds.public_id(target_reply)}"

    assert html =~ ~s(data-highlight-reply="#{PublicIds.public_id(target_reply)}")
    assert html =~ ~s(href="#{expected_href}")
    assert html =~ ~s|data-quote-annotation="cross-thread">(Cross-Thread)</small>|
  end

  test "body_html leaves missing local quote ids as plain text" do
    board = board_fixture()
    thread = thread_fixture(board)

    html =
      PostView.body_html(
        %Eirinchan.Posts.Post{body: ">>999999"},
        board,
        thread,
        Config.compose(nil, %{}, board.config_overrides)
      )

    assert html == "&gt;&gt;999999"
  end
end
