defmodule EirinchanWeb.ManagePageHTML do
  use EirinchanWeb, :html
  import EirinchanWeb.BrowserPostComponents
  import EirinchanWeb.BrowserPageComponents

  alias Eirinchan.Noticeboard.Entry, as: NoticeboardEntry
  alias Eirinchan.Moderation.ModUser
  alias EirinchanWeb.PostView

  embed_templates "manage_page_html/*"

  attr :policy, :map, required: true
  def spam_policy(assigns) do
    ~H"""
    <section id="antispam">
      <h2>Anti-spam</h2>
      <p>Effective posting rules in execution order. The first rejection stops evaluation.
        Edit the JSON below and save to recalculate these values. See config_variables.txt for syntax and examples.</p>
      <details open>
        <summary>Posting filters</summary>
        <pre style="max-height: 30em; overflow: auto">{@policy.rules}</pre>
      </details>
      <details>
        <summary>Limits and other checks</summary>
        <pre style="max-height: 30em; overflow: auto">{@policy.settings}</pre>
      </details>
      <p>Omit <code>filters</code> for generated flood and thread rules.
        Omit <code>guard_filters</code> for the additional site checks.
        An explicit list replaces that group. Password matches are hidden here.</p>
    </section>
    """
  end

  attr :form, :map, required: true

  def ban_user_agent_field(assigns) do
    ~H"""
    <tr>
      <th><label for="user_agent">User-Agent</label></th>
      <td>
        <input
          type="checkbox"
          id="ban_user_agent"
          name="ban_user_agent"
          value="1"
          aria-label="Ban this User-Agent"
          checked={@form["ban_user_agent"]}
          data-toggle-disabled-target="#user_agent"
        />
        <input
          type="text"
          name="user_agent"
          id="user_agent"
          size="60"
          maxlength="1024"
          value={@form["user_agent"]}
          disabled={!@form["ban_user_agent"]}
        />
        <span class="unimportant">Exact match, independent of IP. Shared browser strings may affect other users.</span>
      </td>
    </tr>
    <tr>
      <th><label for="cookie_ref">Cookie</label></th>
      <td>
        <input type="text" name="cookie_ref" id="cookie_ref" size="43" maxlength="43" value={@form["cookie_ref"]} />
        <span class="unimportant">Private browser identifier. Clear to omit from this ban.</span>
      </td>
    </tr>
    """
  end

  attr :post, :map, required: true
  attr :board, :map, required: true
  attr :thread, :map, required: true
  attr :config, :map, required: true
  attr :moderator, :map, default: nil
  attr :secure_manage_token, :string, default: nil
  attr :backlinks_map, :map, default: %{}
  attr :own_post_ids, :any, default: MapSet.new()
  attr :show_yous, :boolean, default: false
  attr :preferred_thread_path, :string, default: nil

  def moderation_post(assigns) do
    ~H"""
    <.browser_post
      post={@post}
      board={@board}
      thread={@thread}
      config={@config}
      moderator={@moderator}
      secure_manage_token={@secure_manage_token}
      backlinks_map={@backlinks_map}
      own_post_ids={@own_post_ids}
      show_yous={@show_yous}
      show_selection={true}
      show_post_button={!is_nil(@post.thread_id)}
      show_post_controls={true}
      show_reply_link={true}
      preferred_thread_path={@preferred_thread_path}
      quote_mode={:navigate}
    />
    """
  end

  def noticeboard_delete_token(%NoticeboardEntry{id: id}) do
    Phoenix.Token.sign(EirinchanWeb.Endpoint, "noticeboard-delete", Integer.to_string(id))
  end

  def noticeboard_page_path(1), do: "/manage/noticeboard"

  def noticeboard_page_path(page_no) when is_integer(page_no) and page_no > 1,
    do: "/manage/noticeboard/#{page_no}"

  def custom_page_path(%{slug: slug}), do: custom_page_path(slug)
  def custom_page_path("faq"), do: "/faq"
  def custom_page_path("flags"), do: "/flags"
  def custom_page_path("formatting"), do: "/formatting"
  def custom_page_path("rules"), do: "/rules"
  def custom_page_path(slug) when is_binary(slug), do: "/pages/#{slug}"

  def mod_role_label(%ModUser{role: role}), do: mod_role_label(role)
  def mod_role_label("admin"), do: "Administrator"
  def mod_role_label("mod"), do: "Moderator"
  def mod_role_label("janitor"), do: "Janitor"
  def mod_role_label(_role), do: "Unknown"

  def ban_reason(%{reason: reason}) when is_binary(reason) do
    case String.trim(reason) do
      "" -> "None"
      trimmed -> trimmed
    end
  end

  def ban_reason(_ban), do: "None"

  def ban_target(%{ip_subnet: ip_subnet}) when is_binary(ip_subnet) do
    case String.trim(ip_subnet) do
      "" -> "Unknown"
      target -> target
    end
  end

  def ban_target(_ban), do: "Unknown"

  def ban_target_known?(%{ip_subnet: ip_subnet}) when is_binary(ip_subnet),
    do: String.trim(ip_subnet) != ""

  def ban_target_known?(_ban), do: false

  def ban_target_href(ban), do: "/mod.php?/IP/#{ban_target_link_value(ban)}"

  defp ban_target_link_value(%{ip_subnet: ip_subnet}) when is_binary(ip_subnet) do
    ip_subnet
    |> String.trim()
    |> String.split("/", parts: 2)
    |> List.first()
  end

  defp ban_target_link_value(ban), do: ban_target(ban)

  def ban_target_kind(%{ip_subnet: ip_subnet}) when is_binary(ip_subnet) do
    if String.contains?(ip_subnet, "/"), do: "range", else: "IP"
  end

  def ban_target_kind(_ban), do: "IP"

  def user_board_labels(%ModUser{role: "admin"}), do: ["all boards"]
  def user_board_labels(%ModUser{all_boards: true}), do: ["all boards"]

  def user_board_labels(%ModUser{board_accesses: accesses}) when is_list(accesses) do
    accesses
    |> Enum.map(fn access -> access.board && access.board.uri end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort()
  end

  def user_board_labels(_user), do: []
end
