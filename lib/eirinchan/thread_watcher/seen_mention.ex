defmodule Eirinchan.ThreadWatcher.SeenMention do
  @moduledoc false

  use Ecto.Schema

  @primary_key false
  schema "seen_watcher_mentions" do
    field :watch_id, :integer, primary_key: true
    field :post_id, :integer, primary_key: true
  end
end
