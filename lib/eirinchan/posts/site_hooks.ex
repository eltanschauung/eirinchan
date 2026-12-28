defmodule Eirinchan.Posts.SiteHooks do
  @moduledoc false

  alias Eirinchan.AprilFoolsTeams
  alias Eirinchan.Posts.Post

  defdelegate assign_team(attrs, config), to: AprilFoolsTeams
  defdelegate contains_sticker?(body, config), to: Eirinchan.WhaleStickers

  # Called inside the post transaction so the counter commits with the post.
  def record_post(%Post{} = post, config, repo) do
    team = post.team

    if AprilFoolsTeams.enabled?(config) and is_integer(team) do
      AprilFoolsTeams.increment_post_count(team, AprilFoolsTeams.image_post?(post), repo)
    else
      :ok
    end
  end
end
