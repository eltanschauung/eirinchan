defmodule Eirinchan.WhaleStickersTest do
  use ExUnit.Case, async: true

  alias Eirinchan.WhaleStickers

  test "matches literal tokens at the start of a line in registry order" do
    short = %{token: "a+b", file: "gem.png"}
    long = %{token: "a+b:wide", file: "gojo.png"}
    line = "\t:a+b:wide: caption"
    short_first = %{whalestickers: [short, long]}
    long_first = %{whalestickers: [long, short]}

    assert WhaleStickers.replace_line(line, short_first) =~ ~s(src="/whalestickers/gem.png")
    assert WhaleStickers.replace_line(line, short_first) =~ ">wide: caption"
    assert WhaleStickers.replace_line(line, long_first) =~ ~s(src="/whalestickers/gojo.png")
    assert WhaleStickers.replace_line(line, long_first) =~ "> caption"
    assert WhaleStickers.contains_sticker?("first line\n" <> line, short_first)
    refute WhaleStickers.contains_sticker?("text :a+b: and :ab:", short_first)
    assert WhaleStickers.replace_line(":ab: plain", short_first) == ":ab: plain"
  end
end
