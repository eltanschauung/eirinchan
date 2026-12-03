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
