import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {JSDOM} from "jsdom";

const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const jquerySource = await readFile(path.join(projectRoot, "priv/static/js/jquery.min.js"), "utf8");
const watcherSource = await readFile(
  path.join(projectRoot, "assets/js/thread-watcher.js"),
  "utf8"
);

test("watcher menu integration is installed when Menu already exists", async () => {
  const dom = new JSDOM("<!doctype html><html><body></body></html>", {
    runScripts: "outside-only",
    url: "https://example.test/bant/"
  });
  const {window} = dom;
  const items = [];
  const callbacks = [];

  window.eval(jquerySource);
  window.Menu = {
    add_item(id, label) {
      items.push({id, label});
    },
    onclick(callback) {
      callbacks.push(callback);
    }
  };

  window.eval(watcherSource);
  window.document.dispatchEvent(new window.Event("DOMContentLoaded", {bubbles: true}));
  await new Promise((resolve) => window.setTimeout(resolve, 0));

  assert.deepEqual(items, [{id: "watch_thread_menu", label: "Watch"}]);
  assert.equal(callbacks.length, 1);

  window.jQuery(window.document).trigger("menu_ready");
  assert.equal(items.length, 1);
  assert.equal(callbacks.length, 1);
  window.close();
});

test("index acknowledges only a visible reply with a You quote marker", async () => {
  const markup = '<meta name="csrf-token" content="test-token"><body data-watcher-you-count="2">' +
    '<div id="board-threads"><div class="thread" data-board="bant" data-thread-id="1" data-watched="true">' +
    '<div class="post reply" id="reply_2"><div class="body"><small id="outside" data-quote-annotation="you"></small></div></div>' +
    '<div class="post reply" id="reply_3"><div class="body"><small id="visible" data-quote-annotation="you"></small></div></div>' +
    '<div class="post reply" id="reply_4"><p class="intro"><small id="backlink" data-quote-annotation="you"></small></p></div>' +
    '</div></div></body>';
  const dom = new JSDOM(markup, {
    runScripts: "outside-only",
    pretendToBeVisual: true,
    url: "https://example.test/bant/"
  });
  const {window} = dom;
  const observed = new Set();
  const requests = [];
  let onIntersection;
  window.IntersectionObserver = class {
    constructor(callback) { onIntersection = callback; }
    observe(node) { observed.add(node.id); }
    unobserve(node) { observed.delete(node.id); }
  };
  window.fetch = async (url, options) => {
    requests.push({url, payload: JSON.parse(options.body)});
    return {ok: true, text: async () => JSON.stringify({
      ok: true, watcher_count: 1, watcher_unread_count: 2, watcher_you_count: 1
    })};
  };

  window.eval(watcherSource);
  await new Promise((resolve) => window.setTimeout(resolve, 0));
  assert.deepEqual([...observed], ["outside", "visible"]);

  onIntersection([
    {target: window.document.getElementById("outside"), isIntersecting: false, intersectionRatio: 0},
    {target: window.document.getElementById("visible"), isIntersecting: true, intersectionRatio: 1}
  ]);
  await new Promise((resolve) => window.setTimeout(resolve, 450));

  assert.deepEqual(requests, [{url: "/watcher/bant/mentions/seen", payload: {post_ids: ["3"]}}]);
  assert.equal(window.document.body.dataset.watcherYouCount, "1");
  assert.equal(window.document.body.dataset.watcherUnreadCount, "2");
  assert.ok(window.document.getElementById("visible"));

  const refreshed = window.document.createElement("div");
  refreshed.className = "post reply";
  refreshed.id = "reply_5";
  refreshed.innerHTML = '<div class="body"><small id="new" data-quote-annotation="you"></small></div>';
  window.document.querySelector(".thread").append(refreshed);
  await new Promise((resolve) => window.setTimeout(resolve, 0));
  assert.ok(observed.has("new"));

  onIntersection([
    {target: window.document.getElementById("new"), isIntersecting: true, intersectionRatio: 1}
  ]);
  await new Promise((resolve) => window.setTimeout(resolve, 450));
  assert.deepEqual(requests[1], {url: "/watcher/bant/mentions/seen", payload: {post_ids: ["5"]}});
  window.close();
});

async function watcherWindow(fetch, shell = "") {
  const dom = new JSDOM(`<meta name="csrf-token" content="csrf"><body>
    <button id="watcher-link"></button>
    <div class="thread" data-board="b" data-thread-id="1" data-watched="false">
      <button data-thread-watch data-watched="false"></button>
    </div>
    <div class="thread" data-board="c" data-thread-id="1" data-watched="false">
      <button data-thread-watch data-watched="false"></button>
    </div>
    ${shell}</body>`, {runScripts: "outside-only", url: "https://example.test/b/"});
  dom.window.fetch = fetch;
  dom.window.eval(watcherSource);
  await new Promise(resolve => dom.window.setTimeout(resolve, 0));
  return dom.window;
}

function success(payload) {
  return {ok: true, text: async () => JSON.stringify({ok: true, ...payload})};
}

test("toggles serialize browser totals, ignore repeated clicks and scope matching IDs by board", async t => {
  const requests = [];
  const window = await watcherWindow((url, options) => {
    const gate = Promise.withResolvers();
    requests.push({url, options, gate});
    return gate.promise;
  });
  t.after(() => window.close());
  const [a, b] = window.document.querySelectorAll("[data-thread-watch]");
  a.click();
  a.click();
  b.click();
  await new Promise(resolve => window.setTimeout(resolve, 0));
  assert.equal(requests.length, 1);
  assert.equal(requests[0].url, "/watcher/b/1");
  assert.equal(requests[0].options.method, "POST");
  assert.equal(requests[0].options.headers["X-CSRF-Token"], "csrf");
  assert.equal(requests[0].options.redirect, "error");
  requests[0].gate.resolve(success({watched: true, watcher_count: 1}));
  await new Promise(resolve => window.setTimeout(resolve, 0));
  assert.equal(requests.length, 2);
  assert.equal(requests[1].url, "/watcher/c/1");
  assert.equal(a.dataset.watched, "true");
  assert.equal(b.dataset.watched, "false");
  requests[1].gate.resolve(success({watched: true, watcher_count: 2}));
  await new Promise(resolve => window.setTimeout(resolve, 0));
  assert.equal(window.EirinchanWatcher.metrics().watcher_count, 2);
  assert.equal(window.document.querySelector("[aria-busy]"), null);
});

test("duplicate seen requests share one PATCH, missing CSRF never starts a write", async t => {
  const requests = [];
  const window = await watcherWindow(async (url, options) => {
    requests.push({url, options});
    return success({watcher_count: 1});
  });
  t.after(() => window.close());
  await Promise.all([window.markWatchedThreadSeen("b", 1, 9), window.EirinchanWatcher.markSeen("b", 1, 9)]);
  assert.equal(requests.length, 1);
  assert.equal(requests[0].options.method, "PATCH");
  assert.deepEqual(JSON.parse(requests[0].options.body), {last_seen_post_id: 9});
  window.document.querySelector("meta").remove();
  assert.equal(await window.markWatchedThreadSeen("b", 1, 10), null);
  assert.equal(requests.length, 1);
});

test("a stale refresh cannot overwrite a newer watcher list or its counts", async t => {
  const reads = [];
  const window = await watcherWindow((url, options) => {
    if (options.method === "DELETE") return success({watcher_count: 0});
    const gate = Promise.withResolvers();
    reads.push(gate);
    return gate.promise;
  }, '<div class="watcher-page-shell"><div class="watcher-page">original</div></div>');
  t.after(() => window.close());
  const watcher = window.EirinchanWatcher;
  const stale = watcher.refresh();
  assert.equal(stale, watcher.refresh());
  await watcher.clear();
  const current = watcher.refresh();
  assert.equal(reads.length, 2);
  function fragment(text, count) {
    return {
      ok: true, headers: new Map([["x-watcher-count", count]]),
      text: async () => '<div class="watcher-page">' + text + '</div>'
    };
  }
  reads[1].resolve(fragment("empty", "0"));
  await current;
  reads[0].resolve(fragment("obsolete", "12"));
  await stale;
  assert.equal(window.document.querySelector(".watcher-page").textContent, "empty");
  assert.equal(watcher.metrics().watcher_count, 0);
});

test("the Options tab opens once, recovers from a failed write and refreshes after unwatch", async t => {
  const {window} = new JSDOM(`<meta name="csrf-token" content="csrf">
    <body><button id="watcher-link"></button>
    <div class="thread" data-board="b" data-thread-id="1" data-watched="true">
      <button data-thread-watch class="watch-thread-link watched" data-watched="true"></button>
    </div></body>`, {runScripts: "outside-only", url: "https://example.test/b/"});
  t.after(() => window.close());
  const options = await readFile(path.join(projectRoot, "assets/js/options.js"), "utf8");
  const alerts = [];
  let reads = 0;
  let writes = 0;
  window.alert = message => alerts.push(message);
  window.fetch = async (url, init) => {
    if (url === "/watcher/fragment") {
      reads++;
      const html = writes < 2
        ? '<a href="#" data-thread-watch data-board="b" data-thread-id="1" data-watched="true">Unwatch</a>'
        : "empty";
      return {
        ok: true,
        headers: new Map([["x-watcher-count", writes < 2 ? "1" : "0"]]),
        text: async () => '<div class="watcher-page">' + html + '</div>'
      };
    }
    assert.equal(url, "/watcher/b/1");
    assert.equal(init.method, "DELETE");
    if (++writes === 1) return {ok: false, status: 503};
    return success({watched: false, watcher_count: 0});
  };
  window.eval(jquerySource);
  window.jQuery.fx.off = true;
  window.eval(options);
  window.eval(watcherSource);
  const tick = () => new Promise(resolve => window.setTimeout(resolve, 0));
  await new Promise(resolve => window.jQuery(() => resolve()));
  window.document.querySelector("#watcher-link").click();
  await tick();
  const panel = window.document.querySelector("#watcher-tab-content");
  assert.equal(reads, 1);
  panel.querySelector("a").click();
  await tick();
  assert.deepEqual(alerts, ["Watcher update failed."]);
  assert.equal(panel.querySelector("a").dataset.watched, "true");
  panel.querySelector("a").click();
  await tick();
  assert.equal(panel.textContent, "empty");
  assert.equal(reads, 2);
  assert.equal(window.document.querySelector(".thread").dataset.watched, "false");
});
