defmodule Eirinchan.Posts.PublicInput do
  @moduledoc false

  alias Eirinchan.Posts.Post

  @fields ~w(name email subject password body embed tag spoiler no_country user_flag flags
             thread post antispam_answer simple_spam captcha captcha_cookie captcha_text g-recaptcha-response h-captcha-response
             file files files[] file_url url)

  # Only these persisted fields are editable through the public posting form.
  @editable_fields ~w(name email subject password body embed tag spoiler)

  @internal_fields Enum.map(Post.__schema__(:fields), &Atom.to_string/1) -- @editable_fields

  # Plug may decode a form field as a nested map, list, or upload. Reject
  # malformed text before any string operations or media work.
  @text_fields ~w(name email subject password body embed tag post file_url url
                  antispam_answer simple_spam captcha captcha_cookie captcha_text g-recaptcha-response h-captcha-response)

  def prepare(attrs, config) do
    fields = filter(attrs, config)

    if Enum.all?(@text_fields, fn field ->
         value = fields[field]
         is_nil(value) or is_binary(value)
       end), do: {:ok, fields}, else: {:error, :invalid_post_fields}
  end

  def filter(attrs, config) when is_map(attrs) do
    hidden_name = Map.get(config, :hidden_input_name)

    for {key, value} <- attrs,
        key = to_string(key),
        key not in @internal_fields,
        key in @fields or Regex.match?(~r/\Afile\d+\z/, key) or
          (key == hidden_name and not String.starts_with?(key, "__")),
        into: %{},
        do: {key, value}
  end
end
