defmodule Eirinchan.BanCookie do
  @moduledoc "Private moderation references derived from verified cookies only."

  def target(request) do
    session_ref(request[:access_session]) || browser_ref(request[:browser_ref])
  end

  def match_options(request) do
    refs = [session_ref(request[:access_session]), browser_ref(request[:browser_ref])]
    [cookie_refs: Enum.reject(refs, &is_nil/1), user_agent: request[:user_agent]]
  end

  defp session_ref(%Eirinchan.AccessSession{cookie_ref: ref}) when is_binary(ref), do: ref
  defp session_ref(%Eirinchan.AccessSession{digest: digest}), do: reference(digest)
  defp session_ref(_), do: nil

  defp browser_ref(ref) do
    if Eirinchan.BrowserIdentity.reference?(ref), do: reference(ref)
  end

  defp reference(value) do
    :crypto.hash(:sha256, ["ban-cookie-v1", value]) |> Base.url_encode64(padding: false)
  end
end
