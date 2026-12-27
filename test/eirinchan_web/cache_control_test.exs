defmodule EirinchanWeb.CacheControlTest do
  use ExUnit.Case, async: true

  alias EirinchanWeb.CacheControl

  test "static responses prevent content sniffing without changing cache policy" do
    conn = Plug.Test.conn(:get, "/js/main.js?v=test-release")
    headers = CacheControl.static_headers(conn)
    assert {"x-content-type-options", "nosniff"} in headers
    assert {"cache-control", "public, max-age=31536000, immutable"} in headers
  end

  test "theme images can be reused during revalidation" do
    assert CacheControl.cache_control_for_request(
             "/stylesheets/assets/background_christmas.jpg",
             ""
           ) ==
             "public, max-age=60, stale-while-revalidate=86400"
  end

  test "unversioned JavaScript keeps the short compatibility cache" do
    assert CacheControl.cache_control_for_request("/js/main.js", "") ==
             "public, max-age=60"
  end

  test "versioned static assets are immutable" do
    assert CacheControl.cache_control_for_request("/js/main.js", "v=release-123") ==
             "public, max-age=31536000, immutable"

    assert CacheControl.cache_control_for_request("/stylesheets/site.css", "v=abc123") ==
             "public, max-age=31536000, immutable"

    assert CacheControl.cache_control_for_request("/whales.jpg", "v=content-sha256") ==
             "public, max-age=31536000, immutable"
  end

  test "malformed and blank versions do not become immutable" do
    assert CacheControl.cache_control_for_request("/js/main.js", "v=") ==
             "public, max-age=60"

    assert CacheControl.cache_control_for_request("/js/main.js", "v=%") ==
             "public, max-age=60"

    assert CacheControl.cache_control_for_request("/whales.jpg", "v=%") ==
             "public, max-age=2592000"
  end
end
