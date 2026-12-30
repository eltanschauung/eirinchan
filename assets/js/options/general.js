(function (window, document) {
  "use strict";

  var $ = window.jQuery;
  var Options = window.Options;
  if (!$ || !Options || typeof Options.add_tab !== "function") return;

  var runtime = window.EirinchanRuntime || {};
  var tab = Options.add_tab("general", "home", translate("General"));
  var preferenceCookieNames = [
    "theme",
    "board_themes",
    "eirinchan_color_scheme",
    "navarrows",
    "show_yous",
    document.querySelector('meta[name="eirinchan:user-flag-cookie-name"]')?.content || "eirinchan_user_flag"
  ];

  function translate(value) {
    return typeof window._ === "function" ? window._(value) : value;
  }

  function storageObject() {
    var result = Object.create(null);
    var storage = window.localStorage;
    for (var index = 0; index < storage.length; index += 1) {
      var key = storage.key(index);
      if (key !== null) result[key] = storage.getItem(key);
    }
    return result;
  }

  function validatedImport(serialized) {
    if (typeof serialized !== "string" || serialized.length > 1_048_576) {
      throw new Error(translate("Storage data is too large."));
    }

    var parsed = JSON.parse(serialized);
    if (!parsed || Array.isArray(parsed) || Object.getPrototypeOf(parsed) !== Object.prototype) {
      throw new Error(translate("Storage data must be a JSON object."));
    }

    var keys = Object.keys(parsed);
    if (keys.length > 1_000) throw new Error(translate("Storage data has too many entries."));

    var normalized = {};
    keys.forEach(function (key) {
      if (!key || key.length > 256 || key === "__proto__" || key === "constructor") {
        throw new Error(translate("Storage data contains an invalid key."));
      }

      var value = parsed[key];
      if (!["string", "number", "boolean"].includes(typeof value) || String(value).length > 1_048_576) {
        throw new Error(translate("Storage data contains an invalid value."));
      }
      normalized[key] = String(value);
    });

    return normalized;
  }

  function writeSnapshot(values) {
    window.localStorage.clear();
    Object.keys(values).forEach(function (key) {
      window.localStorage.setItem(key, values[key]);
    });
  }

  function replaceStorage(values) {
    var previous = storageObject();
    try {
      writeSnapshot(values);
    } catch (_error) {
      writeSnapshot(previous);
      window.alert(translate("Storage import failed. Your previous settings were restored."));
      return false;
    }
    return true;
  }

  function clearWatcher() {
    if (runtime.requestJson) {
      return runtime.requestJson("/watcher", {method: "DELETE", pathPrefix: "/watcher"}).catch(function () {});
    }

    var token = runtime.csrfToken ? runtime.csrfToken(document.body) : null;
    if (!token || !window.fetch) return Promise.resolve();

    return window
      .fetch("/watcher", {
        method: "DELETE",
        headers: {"x-csrf-token": token, "x-requested-with": "XMLHttpRequest"},
        credentials: "same-origin"
      })
      .catch(function () {});
  }

  function clearGoOnyxState() {
    if (!window.fetch) return Promise.resolve();

    return window
      .fetch("/.go-away/clear-state", {
        method: "POST",
        headers: {"x-requested-with": "XMLHttpRequest"},
        credentials: "same-origin",
        cache: "no-store"
      })
      .catch(function () {});
  }

  function clearPreferenceCookies() {
    preferenceCookieNames.forEach(function (name) {
      if (typeof runtime.removeCookie === "function") {
        runtime.removeCookie(name, {path: "/"});
        return;
      }

      var cookie = name + "=; path=/; max-age=0; samesite=lax";
      if (window.location.protocol === "https:") cookie += "; secure";
      document.cookie = cookie;
    });
  }

  function createStorageControls() {
    var controls = $("#options-storage-controls");
    if (controls.length) return controls;

    controls = $(document.createElement("div")).attr("id", "options-storage-controls");
    controls.append($(document.createElement("span")).text(translate("Storage: ")));
    controls.append($(document.createElement("button")).attr({id: "options-storage-export", type: "button"}).text(translate("Export")));
    controls.append($(document.createElement("button")).attr({id: "options-storage-import", type: "button"}).text(translate("Import")));
    controls.append($(document.createElement("button")).attr({id: "options-storage-erase", type: "button"}).text(translate("Erase")));
    controls.append($(document.createElement("input")).attr({id: "options-storage-output", type: "text", hidden: true}).addClass("output"));
    controls.appendTo(tab.content);
    return controls;
  }

  $(function () {
    var preferences = $("#general-preferences");
    if (!preferences.length) preferences = $(document.createElement("div")).attr("id", "general-preferences").appendTo(tab.content);
    createStorageControls();

    $("#options-storage-export").off("click.optionsGeneral").on("click.optionsGeneral", function () {
      var output = $("#options-storage-output").val("").prop("hidden", true);
      try {
        output.val(JSON.stringify(storageObject())).prop("hidden", false).trigger("select");
      } catch (_error) {
        window.alert(translate("Cannot read browser storage."));
      }
    });

    $("#options-storage-import").off("click.optionsGeneral").on("click.optionsGeneral", function () {
      var serialized = window.prompt(translate("Paste your storage data"));
      if (!serialized) return false;

      try {
        var values = validatedImport(serialized);
      } catch (error) {
        window.alert(error instanceof SyntaxError ? translate("Invalid storage JSON.") : error.message);
        return false;
      }

      try {
        if ((values.user_js || values.user_css) &&
            !window.confirm(translate("This backup contains custom JavaScript or CSS that can run on this site. Import only if you trust the source. Continue?"))) return false;
        if (replaceStorage(values)) window.location.reload();
      } catch (_error) {
        window.alert(translate("Storage import failed. Check your saved settings."));
      }
      return false;
    });

    $("#options-storage-erase").off("click.optionsGeneral").on("click.optionsGeneral", function () {
      if (!window.confirm(translate("Are you sure you want to erase your storage? This includes hidden threads, watched threads, post preferences and drafts."))) return;

      try {
        window.localStorage.clear();
      } catch (_error) {}

      try {
        window.sessionStorage.clear();
      } catch (_error) {}

      clearPreferenceCookies();

      Promise.all([clearWatcher(), clearGoOnyxState()]).finally(function () {
        window.location.reload();
      });
    });

    $("#style-select").css({display: "block", float: "none", "margin-bottom": 0}).appendTo(preferences);
    $(document).trigger("general_preferences_ready");
  });
})(window, document);
