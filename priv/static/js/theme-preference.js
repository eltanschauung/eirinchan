(function () {
  "use strict";

  var primary = document.getElementById("stylesheet");
  if (!primary || !primary.dataset.autoThemeDarkHref || !window.matchMedia) return;

  var alternate = document.querySelector("link[data-auto-theme-alternate]");
  var preference = window.matchMedia("(prefers-color-scheme: dark)");
  var selectedStyleMeta = document.querySelector('meta[name="eirinchan:selected-style"]');
  var maxAgeMeta = document.querySelector('meta[name="eirinchan:preference-cookie-max-age"]');
  var maxAge = parseInt(maxAgeMeta && maxAgeMeta.content, 10) || 31536000;
  var active;
  var explicitSelection = new MutationObserver(stopFollowingPreference);

  function applyPreference() {
    var prefix = preference.matches ? "autoThemeDark" : "autoThemeLight";
    var selected = {
      href: primary.dataset[prefix + "Href"],
      label: primary.dataset[prefix + "Label"],
      name: primary.dataset[prefix + "Name"]
    };

    explicitSelection.disconnect();
    primary.removeAttribute("id");
    if (alternate) alternate.removeAttribute("id");
    active = alternate && alternate.getAttribute("href") === selected.href ? alternate : primary;
    active.id = "stylesheet";

    // Keep the legacy style picker pointed at the browser-selected link.
    // The media attributes select the CSS even if this script never runs.
    explicitSelection.observe(active, {attributes: true, attributeFilter: ["href"]});
    window.__eirinchanAutoTheme = selected;
    window.selectedstyle = selected.label;
    if (selectedStyleMeta) selectedStyleMeta.content = selected.label;

    var cookie = "eirinchan_color_scheme=" + (preference.matches ? "dark" : "light") +
      "; path=/; max-age=" + maxAge + "; samesite=lax";
    if (window.location.protocol === "https:") cookie += "; secure";
    document.cookie = cookie;

    if (document.body) {
      document.body.dataset.stylesheet = new URL(selected.href, window.location.href).pathname.split("/").pop();
    }

    var pickerLabel = alternate ? "Device Style" : selected.label;
    document.querySelectorAll("div.styles a[data-style-name]").forEach(function (option) {
      option.classList.toggle("selected", option.dataset.styleName === pickerLabel);
    });

    document.querySelectorAll("[data-style-select] option").forEach(function (option) {
      option.selected = option.value === pickerLabel;
    });
  }

  function stopFollowingPreference() {
    explicitSelection.disconnect();
    preference.removeEventListener("change", applyPreference);
    active.removeAttribute("media");
    var inactive = active === primary ? alternate : primary;
    if (inactive) inactive.remove();
    delete window.__eirinchanAutoTheme;
  }

  preference.addEventListener("change", applyPreference);
  applyPreference();
})();
