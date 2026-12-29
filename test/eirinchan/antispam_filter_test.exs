defmodule Eirinchan.AntispamFilterTest do
  use Eirinchan.DataCase, async: true
  alias Eirinchan.{Antispam, Bans, Moderation, Posts}
  alias Eirinchan.Antispam.{Filter, Policy, Redirects}
  alias Eirinchan.Runtime.Config

  @request %{remote_ip: {192, 0, 2, 30}}
  @ip "192.0.2.30"
  defp config(filters, extra \\ %{}) do
    Config.compose(
      nil,
      Map.merge(%{filters: filters, referer_match: false, use_dnsbl: false}, extra)
    )
  end

  defp reject(condition), do: %{"condition" => condition, "action" => "reject"}

  test "Vichan conditions are conjunctive, case insensitive by key and individually negatable" do
    board = board_fixture()

    attrs = %{
      "body" => "Regards, the Surgeon",
      "name" => "surgeon",
      "thread" => "20",
      "subject" => "a/b",
      "tripcode" => "!test",
      "email" => "sage",
      "password" => "example"
    }

    conditions = %{
      "name" => "/^surgeon$/",
      "body" => "#regards,\\s+(the )?surgeon$#i",
      "OP" => false,
      "subject" => "/a\\/b/",
      "trip" => "!test",
      "email" => "/^sage$/",
      "board" => board.uri,
      "password" => "example",
      "ip" => "~^192\\.~",
      "!has_file" => true
    }

    cfg = config([reject(conditions)])
    assert {:error, :antispam} = Antispam.check_post(board, attrs, @request, cfg)

    for {key, value} <- conditions do
      inverse =
        if String.starts_with?(key, "!"), do: String.slice(key, 1..-1//1), else: "!" <> key

      rule = conditions |> Map.delete(key) |> Map.put(inverse, value) |> reject()
      assert :ok == Antispam.check_post(board, attrs, @request, config([rule]))
    end
  end

  test "invalid conditions and malformed regexes cannot turn into catch-all bans" do
    for condition <- [
          %{},
          %{"!body" => "/[/i"},
          %{"custom" => "other"},
          %{"unknown" => true},
          %{"flood-match" => ["wrong"]}
        ] do
      assert {:error, :invalid_filter} == Filter.validate(%{filters: [reject(condition)]})
    end

    assert {:error, :invalid_filter} ==
             Filter.validate(%{filters: [%{condition: %{body: "yes"}, action: "ban"}]})

    assert {:error, :invalid_filter} ==
             Eirinchan.Settings.update_instance_config_from_json(
               ~S({"filters":[{"condition":{"OP":true},"action":"ban","expires":"oops","reason":"test"}]})
             )
  end

  test "file matching uses any filename and the aggregate hash, independent of board unless selected",
       %{test: id} do
    a = board_fixture()
    b = board_fixture()

    path =
      Path.join(
        System.tmp_dir!(),
        "file-#{:erlang.phash2(id)}-#{System.unique_integer([:positive])}"
      )

    File.write!(path, "abc")
    on_exit(fn -> File.rm(path) end)

    attrs = %{
      "thread" => "1",
      "files" => [
        %Plug.Upload{path: path, filename: "a.png"},
        %Plug.Upload{path: path, filename: "b.JPG"}
      ]
    }

    hex = "900150983cd24fb0d6963f7d28e17f72"
    hash = :crypto.hash(:md5, hex <> hex) |> Base.encode16(case: :lower)

    cfg =
      config([
        reject(%{
          "filehash" => hash,
          "filename" => "/^a/",
          "extension" => "/^jpg$/",
          "has_file" => true
        })
      ])

    assert {:error, :antispam} == Antispam.check_post(a, attrs, @request, cfg)
    rule = fn keys -> config([reject(%{"flood-match" => keys, "flood-time" => 120})]) end
    assert :ok = Antispam.reserve_upload_attempt(a, attrs, @request, rule.(["file"]))

    assert {:error, :antispam} =
             Antispam.check_post(b, attrs, @request, rule.(["file", "isreply"]))

    assert :ok = Antispam.check_post(b, attrs, @request, rule.(["file", "board"]))

    assert :ok =
             Antispam.check_post(
               a,
               Map.delete(attrs, "thread"),
               @request,
               rule.(["file", "isreply"])
             )
  end

  test "flood-count uses matching rows across boards and keeps the activity separate" do
    a = board_fixture()
    b = board_fixture()
    attrs = %{"body" => "test"}

    cfg =
      config(
        [reject(%{"flood-match" => ["ip", "body"], "flood-count" => 2, "flood-time" => 180})],
        %{flood_cache: -1}
      )

    assert 180 == Policy.retention(cfg)
    assert {:ok, _} = Antispam.log_post(a, attrs, @request)
    assert :ok = Antispam.check_post(b, attrs, @request, cfg)
    assert {:ok, _} = Antispam.log_post(b, attrs, @request)
    assert {:error, :antispam} = Antispam.check_post(b, attrs, @request, cfg)
    assert :ok = Antispam.check_post(b, %{"body" => "different"}, @request, cfg)
    assert :ok = Antispam.check_public_action(b, :report, attrs, @request, cfg)
  end

  test "notes and non-rejecting bans execute once on successful text admission" do
    board = board_fixture()

    rule = %{
      condition: %{body: "/test/"},
      action: "ban",
      reason: "test",
      add_note: true,
      reject: false,
      expires: 10800
    }

    cfg = config([rule])

    assert {:ok, _, _} =
             Posts.create_public_post(board, %{"body" => "test", "post" => "New Topic"},
               config: cfg,
               request: @request
             )

    assert [ban] = Bans.list_matching_bans(@ip)
    assert ban.board_id == board.id
    assert DateTime.diff(ban.expires_at, DateTime.utc_now()) in 10790..10800
    assert [%{body: "Autoban message: test"}] = Moderation.list_ip_notes(@ip)
  end

  test "a terminal global ban is committed without a post, and no later rule runs" do
    board = board_fixture()

    rule = %{
      "condition" => %{"OP" => true},
      "action" => "ban",
      "all_boards" => true,
      "reason" => "test",
      "expires" => false
    }

    cfg = config([rule, Map.put(rule, "add_note", true)])

    assert {:error, :banned} =
             Posts.create_public_post(board, %{"body" => "test", "post" => "New Topic"},
               config: cfg,
               request: @request
             )

    assert [%{expires_at: nil, board_id: nil}] = Bans.list_matching_bans(@ip)
    assert [] = Moderation.list_ip_notes(@ip)
  end

  test "simple_spam accepts case-insensitive answers on OPs only and can be disabled on one board" do
    board = board_fixture()
    options = %{"simple_spam" => %{"question" => "Name a colour", "answer" => "Blue"}}
    cfg = Config.compose(nil, options)
    check = &Posts.RequestGuards.validate_antispam_question(&1, &2, &3, @request, board)
    assert {:error, :antispam} = check.(true, %{}, cfg)
    assert :ok = check.(false, %{}, cfg)
    assert :ok = check.(true, %{"simple_spam" => "BLUE"}, cfg)
    assert :ok = check.(true, %{}, Config.compose(nil, options, %{simple_spam: false}))
  end

  test "optional robot tracks only a digest, collapses repeats and enforces a mute" do
    board = board_fixture()
    cfg = config([], %{robot_enable: true, robot_mute_multiplier: 20})
    assert :ok = Antispam.check_post(board, %{"body" => "Blue"}, @request, cfg)

    assert {:error, {:filter_rejected, "You have been muted for 20 seconds."}} =
             Antispam.check_post(board, %{"body" => "BBllue!!!"}, @request, cfg)

    assert {:error, {:filter_rejected, "You are muted" <> _}} =
             Antispam.check_post(board, %{"body" => "Green"}, @request, cfg)
  end

  test "unshorten refuses private, loopback, mapped, documentation and link-local addresses" do
    for addr <- [
          {10, 0, 0, 1},
          {127, 0, 0, 1},
          {169, 254, 169, 254},
          {192, 0, 2, 1},
          {172, 17, 0, 1},
          {0, 0, 0, 0, 0, 65535, 0, 1}
        ] do
      refute Redirects.public?(addr)
    end

    assert ["http://127.0.0.1/a"] == Redirects.destinations("http://127.0.0.1/a")
  end

  test "the generated policy keeps site checks in order, and both groups can be overridden" do
    cfg =
      Config.compose(nil, %{
        block_country_url_only: true,
        user_flag: true,
        flood_time_browser: 5,
        flood_time_client: 6
      })

    rules = Policy.rules(cfg)
    assert hd(rules).condition == %{"custom" => "country_url_only"}
    assert for(%{signal: dim} <- rules, do: dim) == ~w(ip_subnet browser_ref client_key global)
    assert [] == Policy.rules(config([], %{guard_filters: []}))
    assert :ok == Filter.validate(%{guard_filters: rules})
    refute Policy.describe(config([reject(%{"!password" => "sensitive"})])).rules =~ "sensitive"
  end

  test "Vichan wordfilter delimiters, captures, provider aliases and dynamic challenge" do
    opts = %{
      "captcha" => %{
        "provider" => "hcaptcha",
        "hcaptcha" => %{"secret" => "dummy", "sitekey" => "public"},
        "dynamic" => @ip
      },
      "wordfilters" => [["/ca([rt])/i", "$1", true]],
      "image_reject_repost" => false,
      "image_reject_repost_in_thread" => true
    }

    cfg = Config.compose(nil, opts)
    assert cfg.duplicate_file_mode == "thread"
    assert cfg.captcha.enabled
    assert cfg.captcha.sitekey == "public"
    assert cfg.captcha.secret == "dummy"
    assert cfg.captcha.verify_url == "https://api.hcaptcha.com/siteverify"
    assert Eirinchan.Captcha.applies?(cfg.captcha, @request)
    refute Eirinchan.Captcha.applies?(cfg.captcha, %{remote_ip: {192, 0, 2, 10}})
    refute Config.compose(nil, opts, %{captcha: %{provider: false}}).captcha.enabled
    assert %{"body" => "t r"} = Posts.Text.normalize(%{"body" => "Cat car"}, cfg)

    native =
      Config.compose(nil, %{
        "captcha" => %{"provider" => "native", "native" => %{"new_thread_capt" => true}}
      })

    assert native.captcha.mode == "op"
  end

  test "proxy checks are opt-in, and an explicit moderator threshold grants a board-scoped exemption" do
    board = board_fixture()
    {:ok, _} = Bans.create_ban(%{ip_subnet: "192.0.2.42", reason: "test", board_id: board.id})
    request = Map.put(@request, :forwarded_for, "192.0.2.42, 192.0.2.30")
    cfg = config([reject(%{"op" => true})])
    assert :ok == Posts.RequestGuards.validate_ban(%{}, request, board, cfg)

    assert {:error, :banned} ==
             Posts.RequestGuards.validate_ban(%{}, request, board, %{cfg | proxy_check: true})

    admin = Map.put(@request, :moderator, %Eirinchan.Moderation.ModUser{role: "admin"})
    assert {:error, :antispam} == Antispam.check_post(board, %{}, admin, cfg)
    assert :ok == Antispam.check_post(board, %{}, admin, put_in(cfg, [:mod, :bypass_filters], 30))
  end

  test "OCR only rechecks newly matching body rules and restricts arguments" do
    cfg = config([reject(%{"body" => "/image text/i"})])
    board = board_fixture()
    assert :ok = Antispam.check_post(board, %{"body" => "image text"}, @request, cfg, ocr: "more")

    assert {:error, :antispam} =
             Antispam.check_post(board, %{"body" => "caption"}, @request, cfg, ocr: "Image text")

    assert :ok = Filter.validate(%{tesseract_params: "-l eng --psm 6"})
    assert {:error, :invalid_filter} = Filter.validate(%{tesseract_params: "--bad"})

    assert {:error, :invalid_filter} =
             Filter.validate(%{tesseract_preprocess_command: "arbitrary"})
  end

  test "negating the count leaves the other requirements intact" do
    board = board_fixture()
    cfg = config([reject(%{"flood-match" => ["ip"], "flood-time" => 60, "!flood-count" => 2})])
    assert :ok = Antispam.check_post(board, %{}, @request, cfg)
    assert {:ok, _} = Antispam.log_post(board, %{}, @request)
    assert {:error, :antispam} = Antispam.check_post(board, %{}, @request, cfg)
    assert {:ok, _} = Antispam.log_post(board, %{}, @request)
    assert :ok = Antispam.check_post(board, %{}, @request, cfg)
  end
end
