defmodule EirinchanWeb.CaptchaField do
  use Phoenix.Component
  attr(:captcha, :map, required: true)

  def row(assigns) do
    ~H"""
    <tr class="captcha">
      <th>Verification</th>
      <td>
        <%= cond do %>
          <% @captcha.provider == "native" and is_binary(@captcha.native.provider_get) -> %>
            <div data-native-captcha={@captcha.native.provider_get} data-extra={@captcha.native.extra}>
              <iframe sandbox="" title="Captcha" referrerpolicy="no-referrer"></iframe>
              <button type="button">Refresh captcha</button>
              <input type="hidden" name="captcha_cookie" />
              <input type="text" name="captcha_text" placeholder="Captcha" autocomplete="off" />
            </div>
            <script src="/js/native-captcha.js" defer>
            </script>
          <% @captcha.provider == "native" -> %>
            <label data-captcha-lazy>
              <span>{@captcha.challenge || "Captcha"}</span>
              <input type="text" name="captcha" placeholder={@captcha.challenge || "Captcha"} />
            </label>
          <% @captcha.sitekey && @captcha.provider == "recaptcha" -> %>
            <div class="g-recaptcha" data-sitekey={@captcha.sitekey}></div>
            <script src="https://www.google.com/recaptcha/api.js" async defer>
            </script>
          <% @captcha.sitekey && @captcha.provider == "hcaptcha" -> %>
            <div class="h-captcha" data-sitekey={@captcha.sitekey}></div>
            <script src="https://js.hcaptcha.com/1/api.js" async defer>
            </script>
          <% @captcha.provider == "recaptcha" -> %>
            <input type="text" name="g-recaptcha-response" placeholder="reCAPTCHA" data-captcha-lazy />
          <% true -> %>
            <input type="text" name="h-captcha-response" placeholder="hCaptcha" data-captcha-lazy />
        <% end %>
      </td>
    </tr>
    """
  end
end
