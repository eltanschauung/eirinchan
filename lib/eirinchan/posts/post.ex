defmodule Eirinchan.Posts.Post do
  use Ecto.Schema
  import Ecto.Changeset

  alias Eirinchan.CredentialHash

  schema "posts" do
    field :name, :string
    field :email, :string
    field :subject, :string
    field :password, :string
    field :body, :string
    field :cookie_ref, :string, redact: true
    field :user_agent, :string
    field :poll_question, :string
    field :poll_options, {:array, :string}, default: []
    field :embed, :string
    field :flag_codes, {:array, :string}, default: []
    field :flag_alts, {:array, :string}, default: []
    field :tag, :string
    field :proxy, :string
    field :ip_subnet, :string
    field :tripcode, :string
    field :poster_id, :string
    field :file_name, :string
    field :file_path, :string
    field :thumb_path, :string
    field :file_size, :integer
    field :file_type, :string
    field :file_md5, :string
    field :image_width, :integer
    field :image_height, :integer
    field :spoiler, :boolean, default: false
    field :bump_at, :utc_datetime_usec
    field :cached_reply_count, :integer, default: 0
    field :cached_image_count, :integer, default: 0
    field :cached_last_reply_at, :utc_datetime
    field :sticky, :boolean, default: false
    field :locked, :boolean, default: false
    field :cycle, :boolean, default: false
    field :inactive, :boolean, default: false
    field :sage, :boolean, default: false
    field :slug, :string
    field :public_id, :integer
    field :legacy_import_id, :integer
    field :team, :integer
    field :thread_fingerprint, :string
    field :duplicate_post_fingerprint, :string
    field :duplicate_post_identity, :string

    belongs_to :board, Eirinchan.Boards.BoardRecord
    belongs_to :thread, __MODULE__
    has_many :extra_files, Eirinchan.Posts.PostFile

    timestamps(type: :utc_datetime)
  end

  def create_changeset(post, attrs) do
    post
    |> cast(attrs, [
      :board_id,
      :thread_id,
      :name,
      :email,
      :subject,
      :password,
      :body,
      :cookie_ref,
      :user_agent,
      :poll_question,
      :poll_options,
      :embed,
      :flag_codes,
      :flag_alts,
      :tag,
      :proxy,
      :ip_subnet,
      :tripcode,
      :poster_id,
      :file_name,
      :file_path,
      :thumb_path,
      :file_size,
      :file_type,
      :file_md5,
      :image_width,
      :image_height,
      :spoiler,
      :bump_at,
      :cached_reply_count,
      :cached_image_count,
      :cached_last_reply_at,
      :sticky,
      :locked,
      :cycle,
      :inactive,
      :sage,
      :slug,
      :public_id,
      :legacy_import_id,
      :team,
      :thread_fingerprint,
      :duplicate_post_fingerprint,
      :duplicate_post_identity
    ])
    |> update_change(:name, &normalize_string/1)
    |> update_change(:email, &normalize_string/1)
    |> update_change(:subject, &normalize_string/1)
    |> update_change(:password, &normalize_string/1)
    |> update_change(:password, &hash_delete_password/1)
    |> update_change(:body, &normalize_body/1)
    |> update_change(:embed, &normalize_string/1)
    |> ensure_body()
    |> validate_required([:board_id])
    |> foreign_key_constraint(:board_id)
    |> foreign_key_constraint(:thread_id)
    |> check_constraint(:poll_question, name: :posts_poll_shape)
  end

  def thread_state_changeset(post, attrs) do
    post
    |> cast(attrs, [:sticky, :locked, :cycle, :inactive, :sage])
  end

  defp normalize_string(nil), do: nil

  defp normalize_string(value) do
    value
    |> String.trim()
    |> case do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp normalize_body(nil), do: ""

  defp normalize_body(value) do
    value
    |> String.replace("\r\n", "\n")
    |> String.replace("\r", "\n")
    |> String.trim()
  end

  defp hash_delete_password(nil), do: nil

  defp hash_delete_password(password) do
    if CredentialHash.encoded?(password) do
      password
    else
      CredentialHash.hash(password, :post_delete)
    end
  end

  defp ensure_body(changeset) do
    if get_field(changeset, :body) == nil do
      put_change(changeset, :body, "")
    else
      changeset
    end
  end
end
