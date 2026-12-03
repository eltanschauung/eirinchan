defmodule Eirinchan.StickersTest do
  use ExUnit.Case, async: true

  alias Eirinchan.Stickers

  test "matches literal tokens at the start of a line in registry order" do
    short = %{token: "a+b", file: "gem.png"}
    long = %{token: "a+b:wide", file: "gojo.png"}
    line = "\t:a+b:wide: caption"
    short_first = %{stickers: [short, long]}
    long_first = %{stickers: [long, short]}

    assert Stickers.replace_line(line, short_first) =~ ~s(src="/stickers/gem.png")
    assert Stickers.replace_line(line, short_first) =~ ">wide: caption"
    assert Stickers.replace_line(line, long_first) =~ ~s(src="/stickers/gojo.png")
    assert Stickers.replace_line(line, long_first) =~ "> caption"
    assert Stickers.contains_sticker?("first line\n" <> line, short_first)
    refute Stickers.contains_sticker?("text :a+b: and :ab:", short_first)
    assert Stickers.replace_line(":ab: plain", short_first) == ":ab: plain"
  end
end
