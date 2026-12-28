defmodule Eirinchan.Posts.SiteHooks do
  @moduledoc false

  def assign_team(attrs, _config), do: attrs
  def record_post(_post, _config, _repo), do: :ok
  defdelegate contains_sticker?(body, config), to: Eirinchan.Stickers
end
