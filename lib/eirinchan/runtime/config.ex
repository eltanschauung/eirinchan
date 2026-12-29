defmodule Eirinchan.Runtime.Config do
  @moduledoc """
  Builds the effective runtime config with vichan-style precedence:

    * defaults
    * instance overrides
    * board overrides

  Computed defaults are applied after merging, mirroring `loadConfig()`.
  """

  alias Eirinchan.Boards.Board
  alias Eirinchan.PrimaryBoard
  alias Eirinchan.WhaleStickers.Defaults, as: WhaleStickerDefaults

  @bounded_positive_defaults %{
    media_processing_concurrency: {2, 8},
    external_command_max_output_bytes: {262_144, 16_777_216},
    external_command_timeout_ms: {15_000, 60_000},
    announcement_cache_seconds: {30, 3_600},
    recent_theme_cache_seconds: {30, 3_600},
    statistics_challenge_step_percent: {80, 10_000},
    statistics_api_default_hours: {1, 8_760},
    statistics_api_max_hours: {168, 8_760},
    mod_login_max_attempts: {5, 10_000},
    mod_login_username_max_attempts: {10, 10_000},
    mod_login_ip_max_attempts: {20, 10_000},
    mod_username_max_length: {64, 255},
    mod_password_min_length: {12, 4_096},
    mod_password_max_length: {255, 4_096},
    feedback_name_max_length: {255, 255},
    feedback_email_max_length: {255, 255},
    feedback_body_max_length: {4_000, 100_000},
    feedback_comment_max_length: {4_000, 100_000},
    report_reason_max_length: {2_000, 100_000},
    you_markers_max_post_ids: {500, 5_000},
    max_name_length: {35, 255},
    max_email_length: {40, 255},
    max_subject_length: {100, 255},
    max_embed_length: {120, 255},
    post_password_max_length: {18, 255},
    thumbnail_jpeg_quality: {85, 100},
    spoiler_thumbnail_width: {144, 4_096},
    preference_cookie_max_age_seconds: {31_536_000, 315_360_000},
    browser_identity_ttl_seconds: {34_560_000, 315_360_000},
    browser_identity_rotation_seconds: {2_592_000, 315_360_000},
    browser_identity_touch_interval_seconds: {3_600, 31_536_000},
    ip_cloak_ttl_seconds: {604_800, 31_536_000},
    moderation_recent_posts_default: {25, 500},
    moderation_recent_posts_max: {100, 500},
    moderation_log_page_size: {15, 500},
    ip_history_log_limit: {50, 500},
    legacy_ip_log_scan_limit: {1_000, 100_000},
    tf2_player_count_timeout_ms: {2_000, 60_000},
    tf2_player_count_cache_seconds: {60, 3_600}
  }

  @default_config %{
    media_processing_concurrency: 2,
    external_command_max_output_bytes: 262_144,
    external_command_timeout_ms: 15_000,
    root: "/",
    root_file: nil,
    file_post: "post.php",
    file_index: "index.html",
    file_board_index: "index.html",
    file_page: "%d.html",
    file_page50: "%d+50.html",
    file_page_slug: "%d-%s.html",
    file_page50_slug: "%d-%s+50.html",
    file_catalog: "catalog.html",
    file_catalog_page: "catalog/%d.html",
    catalog_name: "Catalog",
    show_catalog_subtitle: true,
    archive_url: false,
    url_favicon: "favicon.ico",
    website_description: "An imageboard powered by Eirinchan.",
    show_styles_block: true,
    stylesheets_board: true,
    default_theme: nil,
    default_theme_dark: nil,
    forced_theme: false,
    file_mod: "mod.php",
    file_script: "main.js",
    additional_javascript: [
      "js/jquery.min.js",
      "js/inline-expanding.js",
      "js/thread-watcher.js",
      "js/blotter.js",
      "js/ruffle.js",
      "js/expand-swf.js"
    ],
    allow_custom_javascript: false,
    allow_remote_script_urls: false,
    allow_analytics_html: false,
    allow_user_custom_code: true,
    security_headers: true,
    additional_javascript_compile: false,
    generation_strategy: "immediate",
    fileboard: false,
    board_path: "%s/",
    board_abbreviation: "%s/",
    board_regex: "[a-zA-Z0-9_]+",
    primary_board_uri: "b",
    show_public_page_banner: false,
    locale: "en",
    timezone: "UTC",
    anonymous: "Anonymous",
    contact_email: "example@example.com",
    global_message: false,
    global_message_refresh_seconds: 30,
    announcement_cache_seconds: 30,
    recent_theme_cache_seconds: 30,
    auto_updater_poll_interval_seconds: 5,
    inline_expand_max: 10,
    statistics_snapshots: true,
    visitor_minimum_age_seconds: 60,
    visitor_identity_churn_limit: 3,
    visitor_identity_churn_window_seconds: 10 * 60,
    statistics_challenge_step_percent: 80,
    statistics_api_default_hours: 1,
    statistics_api_max_hours: 168,
    footer: [
      "All trademarks, copyrights, comments, and images on this page are owned by and are the responsibility of their respective parties."
    ],
    news_blotter_entries: [],
    news_blotter_limit: 100,
    news_maxentries: 10,
    news_blotter_button_label: "View News - {date}",
    noticeboard_page: 50,
    noticeboard_dashboard: 5,
    ban_list_page_size: 50,
    whalestickers: WhaleStickerDefaults.entries(),
    banners: [],
    allow_roll: false,
    try_smarter: false,
    board_locked: false,
    max_polls_per_hour: 2,
    strip_combining_chars: false,
    emojis: true,
    wordfilters: [],
    hidden_input_name: "hash",
    hidden_input_hash: nil,
    genpassword_chars:
      "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789!@#$%^&*()_+",
    ipcrypt_key: "",
    ipcrypt_prefix: "Cloak",
    ipcrypt_immune_ip: "0.0.0.0",
    mod_lock_ip: true,
    mod_session_idle_minutes: 120,
    mod_session_max_hours: 12,
    mod_login_max_attempts: 5,
    mod_login_username_max_attempts: 10,
    mod_login_ip_max_attempts: 20,
    mod_login_window_seconds: 300,
    mod_login_lockout_seconds: 900,
    mod_username_max_length: 64,
    mod_password_min_length: 12,
    mod_password_max_length: 255,
    ip_nulling: false,
    ip_nulling_flags: 0,
    ban_appeals: true,
    ban_appeals_min_length: 60 * 60 * 6,
    ban_appeals_max: 1,
    auto_maintenance: true,
    maintenance_interval_seconds: 60 * 60 * 12,
    antispam_retention_seconds: 60 * 60 * 48,
    simple_spam: nil,
    antispam_question: false,
    antispam_question_answer: nil,
    browser_abuse_challenge_seconds: 60 * 60,
    delete_post_max_age_minutes: 3,
    max_post_deletions_per_hour: 10,
    anti_bump_flood: false,
    max_cites: 45,
    max_cross: 45,
    flood_time: 60,
    flood_ip_count: 5,
    flood_time_ip: 0,
    flood_time_same: 0,
    flood_time_browser: 0,
    flood_browser_count: 1,
    flood_time_client: 0,
    flood_client_count: 1,
    flood_global_window: 60,
    flood_global_count: 300,
    flood_cache: nil,
    mod: %{bypass_filters: 99, flood: nil, postunoriginal: 30},
    tesseract_ocr: false,
    tesseract_params: "",
    tesseract_preprocess_command: "convert -monochrome %s -",
    robot_enable: false,
    robot_strip_repeating: true,
    robot_mute: true,
    robot_mute_hour: 336,
    robot_mute_multiplier: 2,
    robot_mute_descritpion: "You have been muted for unoriginal content.",
    guard_filters: nil,
    filters: nil,
    max_threads_per_hour: 0,
    duplicate_post_window_minutes: 60,
    block_country_url_only: false,
    markup_urls: true,
    max_links: 20,
    duplicate_thread_window_hours: 24,
    board_search: true,
    search_enabled: true,
    search_limit: 100,
    search_page_size: 25,
    search_max_matches: 5_000,
    search_timeout_ms: 3_000,
    search_max_query_length: 256,
    search_max_terms: 12,
    search_queries_per_minutes: [15, 2],
    search_queries_per_minutes_all: [50, 2],
    feedback_submissions_per_minutes: [5, 24 * 60],
    feedback_submissions_per_minutes_all: [50, 2],
    feedback_name_max_length: 255,
    feedback_email_max_length: 255,
    feedback_body_max_length: 4_000,
    feedback_comment_max_length: 4_000,
    report_reason_max_length: 2_000,
    watcher_max_threads: 500,
    you_markers_max_post_ids: 500,
    search_allowed_boards: nil,
    search_disallowed_boards: [],
    early_404: false,
    early_404_page: 3,
    early_404_replies: 5,
    early_404_staged: false,
    early_404_gap: false,
    early_404_gap_warning: 3,
    early_404_gap_deletion: 1,
    early_404_gap_max: 100,
    archive_board: "none",
    archive_min_replies: 0,
    noko50_count: 50,
    noko50_min: 100,
    force_body: false,
    force_body_op: true,
    force_image_op: false,
    allow_sticker_op: false,
    max_name_length: 35,
    max_email_length: 40,
    max_subject_length: 100,
    max_embed_length: 120,
    post_password_max_length: 18,
    max_body: 2_000,
    maximum_lines: 100,
    max_images: 1,
    ip_access_passwords: [],
    field_disable_name: false,
    field_disable_email: false,
    field_disable_subject: false,
    field_disable_reply_subject: true,
    field_disable_password: false,
    post_form_flags: false,
    post_form_embed: true,
    ip_access_auth: %{
      auth_path: "/auth",
      global_max_attempts: 100,
      grant_ttl_hours: 168,
      lockout_seconds: 900,
      max_attempts: 5,
      message: "Enter a password to gain access.",
      title: "IP Access Authentication",
      window_seconds: 300
    },
    threads_per_page: 10,
    max_pages: 10,
    catalog_pagination: false,
    catalog_threads_per_page: 100,
    threads_preview: 5,
    threads_preview_sticky: 1,
    reply_limit: 250,
    reply_hard_limit: 0,
    image_hard_limit: 0,
    spoiler_images: true,
    spoiler_image: "static/spoiler_skillet.png",
    cycle_limit: 1000,
    always_noko: false,
    poster_ids: false,
    poster_id_length: 5,
    april_fools_teams: false,
    secure_trip_salt: ")(*&^%$#@!98765432190zyxwvutsrqponmlkjihgfedcba",
    custom_tripcode: %{},
    slugify: false,
    slug_max_size: 80,
    button_newtopic: "New Thread",
    button_reply: "Reply",
    allowed_tags: false,
    proxy_check: false,
    proxy_save: false,
    enable_embedding: true,
    embed_width: 300,
    embed_height: 246,
    ie_mime_type_detection:
      "/<(?:body|head|html|img|plaintext|pre|script|table|title|a href|channel|scriptlet)/i",
    youtube_js_html:
      "<div class=\"video-container\" data-video=\"$2\">" <>
        "<a href=\"https://youtu.be/$2\" target=\"_blank\" rel=\"noopener noreferrer\" class=\"file\">" <>
        "<img width=\"208\" height=\"156\" src=\"https://img.youtube.com/vi/$2/0.jpg\" class=\"post-image yt-embed\" loading=\"eager\" decoding=\"async\"/>" <>
        "</a></div>",
    embedding: [
      [
        "/^https?:\\/\\/(\\w+\\.)?(?:youtube\\.com\\/watch\\?v=|youtu\\.be\\/)([a-zA-Z0-9\\-_]{10,11})(&.+)?$/i",
        "<div class=\"video-container\" data-video=\"$2\">" <>
          "<a href=\"https://youtu.be/$2\" target=\"_blank\" rel=\"noopener noreferrer\" class=\"file\">" <>
          "<img width=\"208\" height=\"156\" src=\"https://img.youtube.com/vi/$2/0.jpg\" class=\"post-image yt-embed\" loading=\"eager\" decoding=\"async\"/>" <>
          "</a></div>"
      ]
    ],
    dnsbl: [["rbl.efnetrbl.org", 4]],
    dnsbl_exceptions: ["127.0.0.1"],
    use_dnsbl: true,
    ipaccess: false,
    ipaccess_replies: false,
    ipaccess_imagelim: 0,
    ipaccess_time: 0,
    country_flags: false,
    allow_no_country: false,
    country_flags_condensed: true,
    country_flags_condensed_css: "static/flags/flags.css",
    country_flag_data: %{},
    country_flag_fallback: %{code: "us", name: "United States"},
    country_flag_exclusions: ["eu", "ap", "o1", "a1", "a2"],
    geoip2_database_path: nil,
    geoip2_lookup_bin: "mmdblookup",
    display_flags: true,
    uri_flags: "static/flags/%s.png",
    flag_style: "width:16px;height:11px;",
    user_flag: false,
    multiple_flags: false,
    default_user_flag: "country",
    user_flags: %{},
    image_reject_repost: nil,
    image_reject_repost_in_thread: nil,
    duplicate_file_mode: false,
    reject_sample_filenames: false,
    max_filesize: 10 * 1024 * 1024,
    multiimage_method: "split",
    max_filename_display_length: 30,
    thumb_ext: "",
    thumb_keep_animation_frames: 90,
    thumbnail_jpeg_quality: 85,
    spoiler_thumbnail_width: 144,
    strip_exif: true,
    convert_auto_orient: true,
    thumb_width: 208,
    thumb_height: 250,
    thumb_op_width: 250,
    thumb_op_height: 250,
    max_image_width: 0,
    max_image_height: 0,
    file_thumb: nil,
    file_icons: %{
      ".webm" => "video.png",
      ".mp4" => "video.png",
      ".mp3" => "mp3.png",
      ".ogg" => "mp3.png",
      ".flac" => "flac.png",
      ".wav" => "wav.png",
      ".swf" => "swf.png",
      ".pdf" => "file.png",
      "default" => "file.png"
    },
    minimum_copy_resize: false,
    upload_by_url_enabled: false,
    allowed_ext_files_op: nil,
    allowed_ext_files: [
      ".png",
      ".jpg",
      ".jpeg",
      ".gif",
      ".bmp",
      ".webp",
      ".avif",
      ".heic",
      ".webm",
      ".mp4",
      ".jxl",
      ".pdf",
      ".mp3",
      ".ogg",
      ".flac",
      ".wav",
      ".swf"
    ],
    webm: %{
      use_ffmpeg: true,
      allow_audio: true,
      max_length: 720,
      ffmpeg_path: "ffmpeg",
      ffprobe_path: "ffprobe"
    },
    captcha: %{
      enabled: false,
      provider: "native",
      dynamic: false,
      sitekey: nil,
      recaptcha: %{sitekey: nil, secret: nil},
      hcaptcha: %{sitekey: nil, secret: nil},
      native: %{
        provider_get: nil,
        provider_check: nil,
        extra: "abcdefghijklmnopqrstuvwxyz",
        new_thread_capt: false
      },
      expected_response: nil,
      verify_url: nil,
      secret: nil,
      http_timeout_ms: 5_000,
      mode: "always",
      refresh_on_error: true,
      challenge: nil
    },
    api: %{enabled: false},
    lock: %{enabled: "none", path: "tmp/locks"},
    queue: %{enabled: "db", path: "tmp/queue/build", max_attempts: 3},
    purge: [],
    purge_timeout_seconds: 3,
    cookies: %{
      mod: "mod",
      js: "serv",
      jail: true,
      expire: 60 * 60 * 24 * 7,
      httponly: true
    },
    preference_cookie_max_age_seconds: 60 * 60 * 24 * 365,
    browser_identity_ttl_seconds: 400 * 86_400,
    browser_identity_rotation_seconds: 30 * 86_400,
    browser_identity_touch_interval_seconds: 3_600,
    ip_cloak_ttl_seconds: 7 * 24 * 60 * 60,
    moderation_recent_posts_default: 25,
    moderation_recent_posts_max: 100,
    moderation_log_page_size: 15,
    ip_history_log_limit: 50,
    legacy_ip_log_scan_limit: 1_000,
    asset_version: nil,
    custom_javascript: [],
    analytics_html: nil,
    hide_email: false,
    hide_sage: false,
    tf2_player_count_url: "https://kogasa.tf/api/playercount",
    tf2_player_count_timeout_ms: 2_000,
    tf2_player_count_cache_seconds: 60,
    dir: %{
      img: "src/",
      thumb: "thumb/",
      res: "res/"
    },
    log_system: %{
      type: "error_log",
      name: "tinyboard",
      syslog_stderr: false,
      file_path: "/var/log/vichan.log",
      format: "logfmt"
    },
    error: %{
      bot: "Invalid post action.",
      referer: "Invalid referer.",
      tooshort_body: "Body too short.",
      toolong_body: "The body was too long.",
      toomanylines: "Your post contains too many lines!",
      invalid_flag: "Invalid flag selection.",
      antispam: "Spam filter triggered.",
      flood: nil,
      simple_spam: nil,
      unoriginal: "Unoriginal content.",
      muted: "You have been muted for %d seconds.",
      youaremuted: "You are muted for another %d seconds.",
      too_many_threads:
        "The hourly thread limit has been reached. Please post in an existing thread.",
      dnsbl: "Your IP address is listed in %s.",
      toomanylinks: "Too many links; flood detected.",
      toomanycites: "Too many cites; post discarded.",
      toomanycross: "Too many cross-board links; post discarded.",
      captcha: "Captcha validation failed.",
      invalid_embed: "Couldn't make sense of the URL of the video you tried to embed.",
      banned: "You are banned.",
      locked: "Thread locked. You may not reply at this time.",
      reply_hard_limit: "Thread has reached its maximum reply limit.",
      image_hard_limit: "Thread has reached its maximum image limit.",
      board_locked: "Board is locked.",
      password: "Incorrect password.",
      duplicate_post: "You already posted that recently.",
      duplicate_thread: "An identical thread was posted too recently.",
      duplicate_file: "Duplicate file.",
      sample_filename: "Your files contain a sample image. Try again with the full version!",
      file_required: "File required.",
      filetype: "File type not allowed.",
      mime_exploit: "MIME type detection XSS exploit (IE) detected; post discarded.",
      invalid_image: "Invalid image.",
      image_too_large: "Image dimensions too large.",
      file_too_large: "File too large.",
      upload_failed: "Upload failed."
    }
  }

  @type t :: map()

  @deprecated_switch_aliases %{
    "maxLines" => :maximum_lines,
    "maxBody" => :max_body,
    "forceBody" => :force_body,
    "forceBodyOp" => :force_body_op,
    "forceImageOp" => :force_image_op,
    "allowStickerOp" => :allow_sticker_op,
    "countryFlags" => :country_flags,
    "allowNoCountry" => :allow_no_country,
    "countryFlagsCondensed" => :country_flags_condensed,
    "countryFlagsCondensedCss" => :country_flags_condensed_css,
    "countryFlagData" => :country_flag_data,
    "countryFlagFallback" => :country_flag_fallback,
    "countryFlagExclusions" => :country_flag_exclusions,
    "geoip2DatabasePath" => :geoip2_database_path,
    "geoip2LookupBin" => :geoip2_lookup_bin,
    "displayFlags" => :display_flags,
    "uriFlags" => :uri_flags,
    "flagStyle" => :flag_style,
    "userFlag" => :user_flag,
    "userFlags" => :user_flags,
    "defaultUserFlag" => :default_user_flag,
    "multipleFlags" => :multiple_flags,
    "fieldDisableName" => :field_disable_name,
    "fieldDisableEmail" => :field_disable_email,
    "fieldDisableSubject" => :field_disable_subject,
    "fieldDisableReplySubject" => :field_disable_reply_subject,
    "fieldDisablePassword" => :field_disable_password,
    "postFormFlags" => :post_form_flags,
    "postFormEmbed" => :post_form_embed,
    "primaryBoardUri" => :primary_board_uri,
    "stylesheetsBoard" => :stylesheets_board,
    "showCatalogSubtitle" => :show_catalog_subtitle,
    "showPublicPageBanner" => :show_public_page_banner,
    "defaultTheme" => :default_theme,
    "force_theme" => :forced_theme,
    "forceTheme" => :forced_theme,
    "forcedTheme" => :forced_theme,
    "ipAccess" => :ipaccess,
    "ipAccessReplies" => :ipaccess_replies,
    "ipAccessImagelim" => :ipaccess_imagelim,
    "ipAccessImageLim" => :ipaccess_imagelim,
    "ipNulling" => :ip_nulling,
    "ipNullingFlags" => :ip_nulling_flags,
    "banAppeals" => :ban_appeals,
    "banAppealsMinLength" => :ban_appeals_min_length,
    "banAppealsMax" => :ban_appeals_max,
    "antiBumpFlood" => :anti_bump_flood,
    "maxCites" => :max_cites,
    "maxCross" => :max_cross,
    "floodTime" => :flood_time,
    "floodIpCount" => :flood_ip_count,
    "floodTimeIp" => :flood_time_ip,
    "floodTimeSame" => :flood_time_same,
    "floodTimeBrowser" => :flood_time_browser,
    "floodBrowserCount" => :flood_browser_count,
    "floodTimeClient" => :flood_time_client,
    "floodClientCount" => :flood_client_count,
    "floodGlobalWindow" => :flood_global_window,
    "floodGlobalCount" => :flood_global_count,
    "browserAbuseChallengeSeconds" => :browser_abuse_challenge_seconds,
    "maxPostDeletionsPerHour" => :max_post_deletions_per_hour,
    "filters" => :filters,
    "maxThreadsPerHour" => :max_threads_per_hour,
    "duplicatePostWindowMinutes" => :duplicate_post_window_minutes,
    "duplicateThreadWindowHours" => :duplicate_thread_window_hours,
    "blockCountryUrlOnly" => :block_country_url_only,
    "markupUrls" => :markup_urls,
    "maxLinks" => :max_links,
    "boardSearch" => :board_search,
    "searchEnabled" => :search_enabled,
    "searchLimit" => :search_limit,
    "searchPageSize" => :search_page_size,
    "searchMaxMatches" => :search_max_matches,
    "searchTimeoutMs" => :search_timeout_ms,
    "searchMaxQueryLength" => :search_max_query_length,
    "searchMaxTerms" => :search_max_terms,
    "searchQueriesPerMinutes" => :search_queries_per_minutes,
    "searchQueriesPerMinutesAll" => :search_queries_per_minutes_all,
    "feedbackSubmissionsPerMinutes" => :feedback_submissions_per_minutes,
    "feedbackSubmissionsPerMinutesAll" => :feedback_submissions_per_minutes_all,
    "autoUpdaterPollIntervalSeconds" => :auto_updater_poll_interval_seconds,
    "statisticsSnapshots" => :statistics_snapshots,
    "visitorMinimumAgeSeconds" => :visitor_minimum_age_seconds,
    "visitorIdentityChurnLimit" => :visitor_identity_churn_limit,
    "visitorIdentityChurnWindowSeconds" => :visitor_identity_churn_window_seconds,
    "watcherMaxThreads" => :watcher_max_threads,
    "searchAllowedBoards" => :search_allowed_boards,
    "searchDisallowedBoards" => :search_disallowed_boards,
    "early404" => :early_404,
    "early404Page" => :early_404_page,
    "early404Replies" => :early_404_replies,
    "early404Staged" => :early_404_staged,
    "early404Gap" => :early_404_gap,
    "early404GapWarning" => :early_404_gap_warning,
    "early404GapDeletion" => :early_404_gap_deletion,
    "early404GapMax" => :early_404_gap_max,
    "archiveBoard" => :archive_board,
    "archiveMinReplies" => :archive_min_replies,
    "uploadByUrlEnabled" => :upload_by_url_enabled,
    "generationStrategy" => :generation_strategy,
    "replyHardLimit" => :reply_hard_limit,
    "imageHardLimit" => :image_hard_limit,
    "rejectSampleFilenames" => :reject_sample_filenames,
    "maxFilesize" => :max_filesize,
    "thumbWidth" => :thumb_width,
    "thumbHeight" => :thumb_height,
    "thumbOpWidth" => :thumb_op_width,
    "thumbOpHeight" => :thumb_op_height,
    "stripExif" => :strip_exif,
    "convertAutoOrient" => :convert_auto_orient,
    "posterIds" => :poster_ids,
    "posterIdLength" => :poster_id_length,
    "aprilFoolsTeams" => :april_fools_teams,
    "secureTripSalt" => :secure_trip_salt,
    "customTripcode" => :custom_tripcode
  }

  @deprecated_nested_aliases %{
    captcha: %{
      "captchaProvider" => :provider,
      "captchaMode" => :mode,
      "captchaRefreshOnError" => :refresh_on_error,
      "captchaVerifyUrl" => :verify_url,
      "captchaSecret" => :secret,
      "captchaHttpTimeoutMs" => :http_timeout_ms
    }
  }

  @spec default_config() :: t()
  def default_config, do: @default_config

  @spec compose(map() | nil, map(), map(), keyword()) :: t()
  def compose(defaults \\ nil, instance_overrides \\ %{}, board_overrides \\ %{}, opts \\ []) do
    normalized_defaults = normalize_override_keys(defaults || %{})
    normalized_instance = normalize_override_keys(instance_overrides || %{})
    normalized_board = normalize_override_keys(board_overrides || %{})
    base_defaults = deep_merge(default_config(), normalized_defaults)
    board = Keyword.get(opts, :board)
    request_host = Keyword.get(opts, :request_host)

    base_defaults
    |> deep_merge(normalized_instance)
    |> deep_merge(normalized_board)
    |> apply_computed_defaults(board, request_host)
  end

  @spec deep_merge(map(), map()) :: map()
  def deep_merge(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _key, left_value, right_value ->
      if is_map(left_value) and is_map(right_value) do
        deep_merge(left_value, right_value)
      else
        right_value
      end
    end)
  end

  @spec positive_integer(term(), pos_integer()) :: pos_integer()
  def positive_integer(value, _default) when is_integer(value) and value > 0, do: value

  def positive_integer(value, default) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed > 0 -> parsed
      _ -> default
    end
  end

  def positive_integer(_value, default), do: default

  @spec normalize_override_keys(map()) :: map()
  def normalize_override_keys(overrides) when is_map(overrides) do
    Enum.into(overrides, %{}, fn
      {key, value} when is_binary(key) ->
        normalized_key = normalize_override_key(key)
        {normalized_key, normalize_override_value(normalized_key, value)}

      {key, value} when is_atom(key) ->
        normalized_key = normalize_override_key(key)
        {normalized_key, normalize_override_value(normalized_key, value)}

      {key, value} ->
        {key, normalize_override_value(key, value)}
    end)
  end

  defp apply_computed_defaults(config, board, request_host) do
    config
    |> Map.put(:upload_by_url_enabled, false)
    |> Map.put_new(:global_message, false)
    |> Map.put_new(:global_message_refresh_seconds, 30)
    |> Map.put_new(:statistics_snapshots, true)
    |> Map.put_new(:news_blotter_entries, [])
    |> Map.put_new(:news_blotter_limit, 100)
    |> Map.put_new(:noticeboard_page, 50)
    |> Map.put_new(:noticeboard_dashboard, 5)
    |> Map.put_new(:ban_list_page_size, 50)
    |> normalize_spam_options()
    |> ensure_default_filters()
    |> Map.put_new(:post_url, path_join(config.root, config.file_post))
    |> ensure_geoip_defaults()
    |> put_nested_new([:cookies, :path], config.root)
    |> normalize_cookie_names()
    |> Map.put_new(:referer_match, build_referer_match(config, request_host))
    |> ensure_web_assets()
    |> ensure_static_assets()
    |> apply_board_paths(board)
    |> normalize_flags()
    |> normalize_runtime_limits()
  end

  defp normalize_runtime_limits(config) do
    config =
      Enum.reduce(@bounded_positive_defaults, config, fn {key, {default, maximum}}, acc ->
        Map.update(acc, key, default, &bounded_positive_integer(&1, default, maximum))
      end)

    statistics_max = config.statistics_api_max_hours
    moderator_password_max = config.mod_password_max_length
    recent_posts_max = config.moderation_recent_posts_max
    identity_ttl = config.browser_identity_ttl_seconds
    identity_rotation = min(config.browser_identity_rotation_seconds, identity_ttl)

    config
    |> Map.update(:primary_board_uri, "b", &PrimaryBoard.normalize_uri/1)
    |> Map.update(
      :duplicate_post_window_minutes,
      60,
      &bounded_non_negative_integer(&1, 60, 525_600)
    )
    |> Map.update(
      :duplicate_thread_window_hours,
      24,
      &bounded_non_negative_integer(&1, 24, 87_600)
    )
    |> Map.update(
      :max_post_deletions_per_hour,
      10,
      &bounded_non_negative_integer(&1, 10, 1_000_000)
    )
    |> Map.update(
      :visitor_minimum_age_seconds,
      60,
      &bounded_non_negative_integer(&1, 60, 86_400)
    )
    |> Map.update(
      :visitor_identity_churn_limit,
      3,
      &bounded_non_negative_integer(&1, 3, 1_000)
    )
    |> Map.update(
      :visitor_identity_churn_window_seconds,
      10 * 60,
      &bounded_positive_integer(&1, 10 * 60, 86_400)
    )
    |> Map.update(:inline_expand_max, 10, &bounded_non_negative_integer(&1, 10, 10_000))
    |> Map.update(:archive_min_replies, 0, &bounded_non_negative_integer(&1, 0, 1_000_000))
    |> Map.put(
      :statistics_api_default_hours,
      min(config.statistics_api_default_hours, statistics_max)
    )
    |> Map.put(
      :mod_password_min_length,
      min(config.mod_password_min_length, moderator_password_max)
    )
    |> Map.put(
      :moderation_recent_posts_default,
      min(config.moderation_recent_posts_default, recent_posts_max)
    )
    |> Map.put(:browser_identity_rotation_seconds, identity_rotation)
    |> Map.put(
      :browser_identity_touch_interval_seconds,
      min(config.browser_identity_touch_interval_seconds, identity_rotation)
    )
    |> update_in([:queue], &normalize_queue_limits/1)
  end

  defp normalize_queue_limits(queue) when is_map(queue) do
    Map.update(queue, :max_attempts, 3, &bounded_positive_integer(&1, 3, 100))
  end

  defp normalize_queue_limits(_queue),
    do: %{enabled: "db", path: "tmp/queue/build", max_attempts: 3}

  defp bounded_positive_integer(value, default, maximum) do
    value
    |> positive_integer(default)
    |> min(maximum)
  end

  defp bounded_non_negative_integer(value, _default, maximum)
       when is_integer(value) and value >= 0,
       do: min(value, maximum)

  defp bounded_non_negative_integer(value, default, maximum) when is_binary(value) do
    case Integer.parse(value) do
      {parsed, ""} when parsed >= 0 -> min(parsed, maximum)
      _ -> default
    end
  end

  defp bounded_non_negative_integer(_value, default, _maximum), do: default

  defp ensure_web_assets(config) do
    config
    |> Map.put_new(:uri_stylesheets, path_join(config.root, "stylesheets/"))
    |> then(fn updated ->
      updated
      |> Map.put_new(:url_stylesheet, path_join(updated.uri_stylesheets, "style.css"))
      |> Map.put_new(:url_javascript, path_join(updated.root, updated.file_script))
      |> Map.put_new(:additional_javascript_url, updated.root)
      |> Map.put_new(:uri_flags, path_join(updated.root, "static/flags/%s.png"))
    end)
  end

  defp ensure_geoip_defaults(config) do
    case Map.get(config, :geoip2_database_path) do
      path when is_binary(path) ->
        if String.trim(path) == "" do
          Map.put(config, :geoip2_database_path, default_geoip2_database_path())
        else
          config
        end

      _ ->
        Map.put(config, :geoip2_database_path, default_geoip2_database_path())
    end
  end

  defp normalize_spam_options(config) do
    config =
      case config.simple_spam do
        %{question: question, answer: answer} when is_binary(question) ->
          %{config | antispam_question: question, antispam_question_answer: answer}

        false ->
          %{config | antispam_question: false, antispam_question_answer: nil}

        _ ->
          config
      end

    mode =
      cond do
        config.image_reject_repost == true -> "global"
        config.image_reject_repost_in_thread == true -> "thread"
        config.image_reject_repost == false -> false
        true -> config.duplicate_file_mode
      end

    %{config | duplicate_file_mode: mode}
  end

  defp ensure_default_filters(%{filters: nil} = config) do
    Map.put(config, :filters, default_filters(config))
  end

  defp ensure_default_filters(config), do: config

  defp default_filters(config), do: Eirinchan.Antispam.Policy.defaults(config)

  defp default_geoip2_database_path do
    Application.get_env(:eirinchan, :geoip2_database_path)
  end

  defp ensure_static_assets(config) do
    static_dir = Map.get(config.dir, :static, path_join(config.root, "static/"))
    dir = Map.put(config.dir, :static, static_dir)

    config
    |> Map.put(:dir, dir)
    |> Map.put_new(:image_blank, path_join(static_dir, "blank.gif"))
    |> Map.put_new(:image_sticky, path_join(static_dir, "sticky.gif"))
    |> Map.put_new(:image_locked, path_join(static_dir, "locked.gif"))
    |> Map.put_new(:image_bumplocked, path_join(static_dir, "sage.gif"))
    |> Map.put_new(:image_deleted, path_join(static_dir, "deleted.png"))
    |> Map.put_new(:image_no_file, path_join(static_dir, "no_file.png"))
    |> Map.put_new(:image_cyclical, path_join(static_dir, "cycle.png"))
    |> Map.put_new(:image_gap, path_join(static_dir, "gap.png"))
  end

  defp apply_board_paths(config, nil), do: config

  defp apply_board_paths(config, %Board{} = board) do
    config
    |> Map.put_new(:uri_thumb, board_asset_path(config, board.dir, config.dir.thumb))
    |> Map.put_new(:uri_img, board_asset_path(config, board.dir, config.dir.img))
  end

  defp normalize_override_key(key) when is_binary(key) do
    Map.get(@deprecated_switch_aliases, key) ||
      try do
        String.to_existing_atom(key)
      rescue
        ArgumentError -> key
      end
  end

  defp normalize_override_key(key) when is_atom(key) do
    Map.get(@deprecated_switch_aliases, Atom.to_string(key), key)
  end

  defp normalize_override_value(_key, %{__struct__: _} = value), do: value

  # These maps contain administrator-defined names, not config field names.
  # Their keys must not depend on which atoms the runtime has already loaded.
  defp normalize_override_value(key, value)
       when key in [:allowed_tags, :user_flags] and is_map(value) do
    Map.new(value, fn {name, label} -> {to_string(name), label} end)
  end

  defp normalize_override_value(:captcha, value) when is_map(value) do
    normalized = normalize_map(:captcha, value)

    case normalized do
      %{provider: false} ->
        Map.put(normalized, :enabled, false)

      %{provider: provider} when provider in ["native", "recaptcha", "hcaptcha"] ->
        Map.put_new(normalized, :enabled, true)

      _ ->
        normalized
    end
  end

  defp normalize_override_value(key, value) when is_map(value), do: normalize_map(key, value)

  defp normalize_override_value(_key, value) when is_list(value),
    do: Enum.map(value, &normalize_override_value(nil, &1))

  defp normalize_override_value(_key, value), do: value

  defp normalize_map(key, value) do
    nested_aliases = Map.get(@deprecated_nested_aliases, key, %{})

    value
    |> Enum.into(%{}, fn
      {nested_key, nested_value} when is_binary(nested_key) ->
        normalized_nested_key =
          Map.get(nested_aliases, nested_key) ||
            try do
              String.to_existing_atom(nested_key)
            rescue
              ArgumentError -> nested_key
            end

        {normalized_nested_key, normalize_override_value(normalized_nested_key, nested_value)}

      {nested_key, nested_value} when is_atom(nested_key) ->
        {nested_key, normalize_override_value(nested_key, nested_value)}

      {nested_key, nested_value} ->
        {nested_key, normalize_override_value(nested_key, nested_value)}
    end)
  end

  defp normalize_flags(config) do
    config =
      config
      |> Map.put_new(:user_flag, false)
      |> Map.put_new(:multiple_flags, false)
      |> Map.put_new(:default_user_flag, "country")
      |> Map.put_new(:user_flags, %{})
      |> normalize_captcha()

    normalized_default =
      normalize_default_user_flag(config.default_user_flag, config.multiple_flags)

    if config.user_flag do
      %{config | default_user_flag: normalized_default}
    else
      %{config | default_user_flag: normalized_default, multiple_flags: false}
    end
  end

  defp normalize_captcha(config) do
    captcha =
      config
      |> Map.get(:captcha, %{})
      |> Map.put_new(:enabled, false)
      |> Map.put_new(:provider, "native")
      |> Map.put_new(:expected_response, nil)
      |> Map.put_new(:verify_url, nil)
      |> Map.put_new(:secret, nil)
      |> Map.put_new(:http_timeout_ms, 5_000)
      |> Map.put_new(:mode, "always")
      |> Map.put_new(:refresh_on_error, true)
      |> Map.put_new(:challenge, nil)
      |> Map.update!(:mode, fn mode ->
        mode
        |> to_string()
        |> String.trim()
        |> String.downcase()
        |> case do
          "op" -> "op"
          "reply" -> "reply"
          "none" -> "none"
          _ -> "always"
        end
      end)

    captcha =
      case captcha.provider do
        "native" ->
          if captcha.native.new_thread_capt, do: %{captcha | mode: "op"}, else: captcha

        "recaptcha" ->
          remote_provider(
            captcha,
            captcha.recaptcha,
            "https://www.google.com/recaptcha/api/siteverify"
          )

        "hcaptcha" ->
          remote_provider(captcha, captcha.hcaptcha, "https://api.hcaptcha.com/siteverify")

        _ ->
          captcha
      end

    Map.put(config, :captcha, captcha)
  end

  defp remote_provider(captcha, provider, url) do
    %{
      captcha
      | sitekey: provider.sitekey || captcha.sitekey,
        secret: provider.secret || captcha.secret,
        verify_url:
          captcha.verify_url ||
            if(provider.secret || provider.sitekey || captcha.sitekey, do: url)
    }
  end

  defp normalize_default_user_flag(default_user_flag, true) do
    default_user_flag
    |> to_string()
    |> String.split(",", trim: false)
    |> Enum.map(&(String.trim(&1) |> String.downcase()))
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(",")
    |> case do
      "" -> "country"
      value -> value
    end
  end

  defp normalize_default_user_flag(default_user_flag, false) do
    default_user_flag
    |> to_string()
    |> String.trim()
    |> String.downcase()
    |> case do
      "" -> "country"
      value -> value
    end
  end

  defp normalize_cookie_names(config) do
    cookie_name =
      case {get_in(config, [:cookies, :jail]), get_in(config, [:cookies, :mod]), config.root} do
        {true, name, "/"} -> "__Host-" <> String.trim_leading(to_string(name), "__Host-")
        {true, name, _root} -> "__Secure-" <> String.trim_leading(to_string(name), "__Secure-")
        {_jail, name, _root} -> to_string(name)
      end

    put_nested_new(config, [:cookies, :mod_cookie_name], cookie_name)
  end

  defp put_nested_new(config, [key], value), do: Map.put_new(config, key, value)

  defp put_nested_new(config, [key | rest], value) do
    nested =
      config
      |> Map.get(key, %{})
      |> put_nested_new(rest, value)

    Map.put(config, key, nested)
  end

  defp build_referer_match(_config, nil), do: ~r//

  defp build_referer_match(config, request_host) do
    prefix =
      if String.match?(config.root, ~r/^https?:\/\//) do
        ""
      else
        "https?:\\/\\/#{Regex.escape(request_host)}"
      end

    board_path = interpolate_path_pattern(config.board_path, config.board_regex)
    board_index_path = interpolate_board_index_pattern(config.board_path, config.board_regex)
    res_path = Regex.escape(config.dir.res)
    file_index = Regex.escape(config.file_index)
    file_page = interpolate_integer_pattern(config.file_page)
    file_page50 = interpolate_integer_pattern(config.file_page50)
    file_page_slug = interpolate_thread_slug_pattern(config.file_page_slug)
    file_page50_slug = interpolate_thread_slug_pattern(config.file_page50_slug)
    file_catalog = Regex.escape(config.file_catalog)
    file_catalog_page = interpolate_integer_pattern(config.file_catalog_page)
    mod_path = Regex.escape(config.file_mod)

    Regex.compile!(
      "^" <>
        prefix <>
        Regex.escape(config.root) <>
        "(" <>
        board_index_path <>
        "(#{file_index}|#{file_page}|#{file_catalog}|#{file_catalog_page})?" <>
        "|" <>
        board_path <>
        res_path <>
        "(#{file_page}|#{file_page50}|#{file_page_slug}|#{file_page50_slug})" <>
        "|" <>
        mod_path <>
        "\\?/.*" <>
        ")([#?](.+)?)?$",
      "ui"
    )
  end

  defp interpolate_board_index_pattern(template, board_regex) do
    template
    |> interpolate_path_pattern(board_regex)
    |> case do
      "" ->
        ""

      pattern ->
        if String.ends_with?(pattern, "/") do
          String.trim_trailing(pattern, "/") <> "/?"
        else
          pattern
        end
    end
  end

  defp interpolate_path_pattern(template, board_regex) do
    template
    |> Regex.escape()
    |> String.replace("%s", board_regex)
  end

  defp interpolate_integer_pattern(template) do
    template
    |> Regex.escape()
    |> String.replace("%d", "\\d+")
  end

  defp interpolate_thread_slug_pattern(template) do
    template
    |> Regex.escape()
    |> String.replace("%d", "\\d+")
    |> String.replace("%s", "[a-z0-9-]+")
  end

  defp board_asset_path(config, board_dir, suffix) do
    path_join(config.root, board_dir, suffix)
  end

  defp path_join(left, right), do: path_join(left, nil, right)

  defp path_join(left, middle, right) when is_binary(left) do
    if String.starts_with?(left, ["http://", "https://"]) do
      uri = URI.parse(left)
      path = path_join(uri.path || "/", middle, right)
      %{uri | path: path} |> URI.to_string()
    else
      join_relative_path(left, middle, right)
    end
  end

  defp path_join(left, middle, right) do
    join_relative_path(left, middle, right)
  end

  defp join_relative_path(left, middle, right) do
    preserve_trailing_slash? =
      [right, middle, left]
      |> Enum.reject(&is_nil/1)
      |> List.first()
      |> to_string()
      |> String.ends_with?("/")

    [left, middle, right]
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&trim_path_segment/1)
    |> Enum.reject(&(&1 == ""))
    |> case do
      [] -> "/"
      segments -> join_segments(segments, left, preserve_trailing_slash?)
    end
  end

  defp trim_path_segment(segment) do
    segment
    |> to_string()
    |> String.trim()
    |> String.trim("/")
  end

  defp join_segments(segments, original_left, preserve_trailing_slash?) do
    joined = Enum.join(segments, "/")

    base =
      cond do
        String.starts_with?(to_string(original_left), "/") ->
          "/" <> joined

        true ->
          joined
      end

    if preserve_trailing_slash?, do: base <> "/", else: base
  end
end
