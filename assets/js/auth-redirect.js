(function (window, document) {
  "use strict";

  var form = document.getElementById("auth-form");
  var code = form.querySelector('input[type="password"]');
  var button = form.querySelector("button");
  var status = document.getElementById("auth-status");
  var link = document.getElementById("auth-continue");

  function granted(path) {
    var destination = new URL(path, window.location.href);
    if (destination.origin !== window.location.origin || destination.protocol !== window.location.protocol) {
      throw new Error("Invalid destination");
    }
    code.value = "";
    code.disabled = true;
    button.disabled = true;
    status.textContent = "Access granted.";
    link.href = destination.href;
    link.hidden = false;
    window.setTimeout(function () { window.location.replace(destination.href); }, 3000);
  }

  if (document.body.dataset.redirectUrl) {
    granted(document.body.dataset.redirectUrl);
    return;
  }
  if (!window.fetch || !window.FormData || !window.URLSearchParams) return;

  // Keep the native masked input and a working HTML form when scripts are off.
  // Supply the field name only in the request, after explicit interaction.
  code.removeAttribute("name");
  code.readOnly = document.activeElement !== code;
  code.addEventListener("focus", function () {
    if (!button.disabled) code.readOnly = false;
  });
  code.addEventListener("blur", function () { code.readOnly = true; });
  code.addEventListener("input", function () {
    code.removeAttribute("aria-invalid");
    status.textContent = "";
  });

  form.addEventListener("submit", async function (event) {
    event.preventDefault();
    if (button.disabled) return;
    if (!code.value) {
      code.focus();
      return;
    }

    var data = new URLSearchParams(new FormData(form));
    data.set("password", code.value);
    button.disabled = true;
    code.readOnly = true;
    form.setAttribute("aria-busy", "true");
    status.textContent = "Checking…";
    try {
      var response = await window.fetch(form.action, {
        method: "POST", credentials: "same-origin", mode: "same-origin",
        redirect: "error", cache: "no-store",
        headers: {"X-Eirinchan-Auth": "inline"}, body: data
      });
      var result = await response.json();
      if (response.status === 403 && result.banned) {
        code.value = "";
        code.disabled = true;
        window.location.replace(form.action + "?banned=1");
        return;
      }
      if (response.ok && typeof result.redirect === "string") {
        granted(result.redirect);
        return;
      }
      status.textContent = result.error || "Unable to check access. Please try again.";
      if (response.status === 422) {
        code.setAttribute("aria-invalid", "true");
        code.value = "";
      }
    } catch (_error) {
      status.textContent = "Unable to check access. Please try again.";
    } finally {
      form.removeAttribute("aria-busy");
      if (!code.disabled) {
        button.disabled = false;
        code.readOnly = false;
        code.focus({preventScroll: true});
      }
    }
  });
})(window, document);
