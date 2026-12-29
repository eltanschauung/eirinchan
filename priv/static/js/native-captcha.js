for (const box of document.querySelectorAll("[data-native-captcha]:not([data-ready])")) {
  box.dataset.ready = "1";
  const button = box.querySelector("button");
  const frame = box.querySelector("iframe");
  const cookie = box.querySelector("[name=captcha_cookie]");
  async function refresh() {
    cookie.value = "";
    box.querySelector("[name=captcha_text]").value = "";
    button.disabled = true;
    try {
      const url = new URL(box.dataset.nativeCaptcha, location.href);
      url.searchParams.set("mode", "get");
      url.searchParams.set("extra", box.dataset.extra);
      const response = await fetch(url, {cache: "no-store", credentials: "omit", referrerPolicy: "no-referrer"});
      if (!response.ok) throw new Error();
      const challenge = await response.json();
      if (!challenge.cookie || !challenge.captchahtml) throw new Error();
      frame.srcdoc = '<meta http-equiv="Content-Security-Policy" content="default-src &#39;none&#39;; style-src &#39;unsafe-inline&#39;">' + challenge.captchahtml;
      cookie.value = challenge.cookie;
    } catch {
      frame.srcdoc = "Captcha unavailable. Try refreshing.";
    } finally {
      button.disabled = false;
    }
  }
  button.addEventListener("click", refresh);
  refresh();
}
