defmodule Eirinchan.Scratch do
  @moduledoc false

  # ExUnit's :tmp_dir tag deletes and recreates paths under checkout tmp.
  def directory do
    name = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    path = Path.join(System.tmp_dir!(), "eirinchan-" <> name)
    File.mkdir!(path)
    ExUnit.Callbacks.on_exit(fn -> File.rm_rf!(path) end)
    path
  end
end
