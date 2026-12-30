import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {JSDOM} from "jsdom";

const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const jquerySource = await readFile(path.join(projectRoot, "priv/static/js/jquery.min.js"), "utf8");
const generalSource = await readFile(path.join(projectRoot, "assets/js/options/general.js"), "utf8");

async function generalOptionsWindow(runtime = {}) {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", {
    runScripts: "outside-only",
    url: "https://example.test/bant/"
  });
  const {window} = dom;
  const content = window.document.createElement("div");

  window.document.body.append(content);
  window._ = (value) => value;
  window.confirm = () => true;
  window.EirinchanRuntime = {
    requestJson() {
      return new Promise(() => {});
    },
    ...runtime
  };
  window.Options = {
    add_tab() {
      return {content};
    }
  };
  window.eval(jquerySource);
  window.eval(generalSource);
  await new Promise((resolve) => window.jQuery(() => resolve()));
  return window;
}

test("erasing options storage removes all theme cookies and browser storage", async () => {
  const removed = [];
  const requests = [];
  const window = await generalOptionsWindow({
    removeCookie(name, options) {
      removed.push([name, options]);
    }
  });
  window.fetch = (url, options) => {
    requests.push([url, options]);
    return Promise.resolve({ok: true});
  };

  window.localStorage.setItem("selected", "tomorrow");
  window.sessionStorage.setItem("temporary", "value");
  window.document.getElementById("options-storage-erase").click();

  assert.equal(window.localStorage.length, 0);
  assert.equal(window.sessionStorage.length, 0);
  assert.deepEqual(
    removed.map(([name, options]) => [name, options.path]),
    [
      ["theme", "/"],
      ["board_themes", "/"],
      ["eirinchan_color_scheme", "/"],
      ["navarrows", "/"],
      ["show_yous", "/"],
      ["eirinchan_user_flag", "/"]
    ]
  );
  assert.equal(requests.length, 1);
  assert.equal(requests[0][0], "/.go-away/clear-state");
  assert.equal(requests[0][1].method, "POST");
  assert.equal(requests[0][1].credentials, "same-origin");
  assert.equal(requests[0][1].headers["x-requested-with"], "XMLHttpRequest");
});

test("erasing options storage expires theme cookies without the runtime helper", async () => {
  const window = await generalOptionsWindow();

  window.document.cookie = "theme=tomorrow; path=/";
  window.document.cookie = "board_themes=%7B%7D; path=/";
  window.document.cookie = "eirinchan_color_scheme=dark; path=/";
  window.document.cookie = "eirinchan_user_flag=country%2Cmeiling; path=/";
  window.document.getElementById("options-storage-erase").click();

  assert.equal(window.document.cookie, "");
});

test("partial imports roll back on quota failure and custom code needs consent", async t => {
  const window = await generalOptionsWindow();
  t.after(() => window.close());
  const storage = window.localStorage;
  storage.setItem("draft", "keep");
  const alerts = [];
  window.alert = message => alerts.push(message);
  const original = window.Storage.prototype.setItem;
  window.Storage.prototype.setItem = function (key, value) {
    if (key === "overflow") throw new window.DOMException("Full", "QuotaExceededError");
    original.call(this, key, value);
  };
  const button = window.document.getElementById("options-storage-import");
  window.prompt = () => JSON.stringify({draft: "replace", overflow: "large"});
  button.click();
  assert.match(alerts[0], /restored/);
  assert.equal(storage.getItem("draft"), "keep");
  window.confirm = () => false;
  window.prompt = () => JSON.stringify({user_js: "example"});
  button.click();
  assert.equal(storage.getItem("user_js"), null);
  assert.equal(storage.getItem("draft"), "keep");
});
