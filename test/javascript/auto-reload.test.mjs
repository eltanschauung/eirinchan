import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {JSDOM} from "jsdom";

const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const jquerySource = await readFile(path.join(projectRoot, "priv/static/js/jquery.min.js"), "utf8");
const liveContentSource = await readFile(path.join(projectRoot, "assets/js/live-content.js"), "utf8");
const updaterSource = await readFile(path.join(projectRoot, "assets/js/auto-reload.js"), "utf8");

function delay(milliseconds) {
  return new Promise((resolve) => setTimeout(resolve, milliseconds));
}

async function waitForRequest(requests, index) {
  for (let i = 0; i < 200 && !requests[index]; i++) await delay(5);
  assert.ok(requests[index], "expected a live refresh request");
  return requests[index];
}

async function setup({deleteChecked = false, configureWindow, pageKind = "index"} = {}) {
  const refreshTarget = pageKind === "thread"
    ? `<form data-post-form></form>
      <div id="thread-refresh-target" data-fragment-md5="current">
        <div class="post reply" id="reply_1" data-fragment-version="one"></div>
        <br class="clear">
      </div>
      <a id="bottom"></a>`
    : `<div id="board-refresh-target" data-fragment-md5="current">
        <input type="checkbox" class="delete" id="delete_1" ${deleteChecked ? "checked" : ""}>
      </div>`;

  const dom = new JSDOM(`<!doctype html><html><head><title>Board</title></head><body>
    <div id="updater" data-live-updater data-page-kind="${pageKind}" data-poll-interval-seconds="0.01">
      <input id="auto_update_status" type="checkbox">
      <span id="update_secs"></span>
      <a href="#" id="update_thread" aria-pressed="true">Live</a>
    </div>
    ${refreshTarget}
  </body></html>`, {
    runScripts: "outside-only",
    url: "https://example.test/bant/"
  });

  const requests = [];
  dom.window.eval(jquerySource);
  if (configureWindow) configureWindow(dom.window);
  dom.window.eval(liveContentSource);
  dom.window.jQuery.ajax = (options) => {
    const doneCallbacks = [];
    const failCallbacks = [];
    const alwaysCallbacks = [];
    const request = {
      options,
      aborted: false,
      done(callback) {
        doneCallbacks.push(callback);
        return request;
      },
      fail(callback) {
        failCallbacks.push(callback);
        return request;
      },
      always(callback) {
        alwaysCallbacks.push(callback);
        return request;
      },
      abort() {
        request.aborted = true;
        failCallbacks.forEach((callback) => callback({}, "abort", "abort"));
        alwaysCallbacks.forEach((callback) => callback());
      },
      resolve(markup, {status = 200, textStatus = "success"} = {}) {
        const xhr = {status};
        doneCallbacks.forEach((callback) => callback(markup, textStatus, xhr));
        alwaysCallbacks.forEach((callback) => callback(xhr, textStatus));
      }
    };

    requests.push(request);
    return request;
  };

  dom.window.eval(updaterSource);
  await new Promise((resolve) => dom.window.jQuery(() => resolve()));
  return {dom, requests};
}

test("a checked delete control pauses live updates until it is cleared", async () => {
  const {dom, requests} = await setup({deleteChecked: true});
  const toggle = dom.window.document.getElementById("update_thread");
  const checkbox = dom.window.document.getElementById("delete_1");

  await delay(25);
  assert.equal(requests.length, 0);
  assert.equal(toggle.getAttribute("aria-pressed"), "false");
  assert.equal(dom.window.auto_reload_enabled, false);

  checkbox.checked = false;
  dom.window.jQuery(checkbox).trigger("change");
  await waitForRequest(requests, 0);

  assert.equal(requests.length, 1);
  assert.equal(toggle.getAttribute("aria-pressed"), "true");
  assert.equal(dom.window.auto_reload_enabled, true);
  dom.window.close();
});

test("checking a delete control aborts an in-flight update", async () => {
  const {dom, requests} = await setup();
  const toggle = dom.window.document.getElementById("update_thread");
  const checkbox = dom.window.document.getElementById("delete_1");

  await waitForRequest(requests, 0);
  assert.equal(requests.length, 1);

  checkbox.checked = true;
  dom.window.jQuery(checkbox).trigger("change");

  assert.equal(requests[0].aborted, true);
  assert.equal(toggle.getAttribute("aria-pressed"), "false");
  assert.equal(dom.window.auto_reload_enabled, false);
  dom.window.close();
});

test("index features prepare a replacement before the updater commits it", async () => {
  const calls = [];
  const {dom, requests} = await setup({
    configureWindow(window) {
      window.EirinchanPostFilter = {
        prepareReplacement(current, replacement) {
          calls.push({
            currentConnected: current.isConnected,
            replacementInLiveDocument: window.document.contains(replacement)
          });
          replacement.dataset.filtersPrepared = "true";
        }
      };
    }
  });

  await waitForRequest(requests, 0);
  assert.equal(requests.length, 1);

  requests[0].resolve(`<!doctype html><html><body>
    <div id="board-refresh-target" data-fragment-md5="next">
      <div id="board-threads">
        <div class="thread" id="thread_100" data-board="bant" data-thread-id="100">
          <div class="post op" id="op_100"></div>
        </div>
      </div>
    </div>
  </body></html>`);

  const replacement = dom.window.document.getElementById("board-refresh-target");
  assert.deepEqual(calls, [{currentConnected: true, replacementInLiveDocument: false}]);
  assert.equal(replacement.dataset.filtersPrepared, "true");
  dom.window.close();
});

test("a reply post invalidates an older in-flight thread fragment", async () => {
  const {dom, requests} = await setup({pageKind: "thread"});
  const $ = dom.window.jQuery;
  const form = dom.window.document.querySelector("form[data-post-form]");
  const target = dom.window.document.getElementById("thread-refresh-target");

  await waitForRequest(requests, 0);
  assert.equal(requests.length, 1);

  $(form).data("ajax-posting", true);
  $(dom.window.document).trigger("ajax_before_post", [new dom.window.FormData(), form]);

  assert.equal(requests[0].aborted, true);

  target.insertAdjacentHTML(
    "beforeend",
    '<div class="post reply" id="reply_2" data-fragment-version="two"></div><br class="clear">'
  );

  requests[0].resolve(`<!doctype html><html><body>
    <div id="thread-refresh-target" data-fragment-md5="stale">
      <div class="post reply" id="reply_1" data-fragment-version="one"></div>
    </div>
  </body></html>`);

  assert.ok(dom.window.document.getElementById("reply_2"));
  assert.equal(target.dataset.fragmentMd5, "current");

  $(form).removeData("ajax-posting");
  $(dom.window.document).trigger("ajax_after_post", [{id: 2}, form]);
  assert.equal(requests.length, 2);

  requests[1].resolve(`<!doctype html><html><body>
    <div id="thread-refresh-target" data-fragment-md5="fresh">
      <div class="post reply" id="reply_1" data-fragment-version="one"></div>
      <div class="post reply" id="reply_2" data-fragment-version="two"></div>
    </div>
  </body></html>`);

  assert.ok(dom.window.document.getElementById("reply_2"));
  assert.equal(target.dataset.fragmentMd5, "fresh");
  dom.window.close();
});

test("thread updates replace changed ownership markers but retain unchanged replies", async () => {
  const {dom, requests} = await setup({pageKind: "thread"});
  const target = dom.window.document.getElementById("thread-refresh-target");
  const oldChanged = dom.window.document.getElementById("reply_1");
  target.insertAdjacentHTML("beforeend", '<div class="post reply" id="reply_2" data-fragment-version="stable"></div><br class="clear">');
  const oldUnchanged = dom.window.document.getElementById("reply_2");
  const observer = new dom.window.MutationObserver(() => {});
  observer.observe(target, {childList: true});
  await waitForRequest(requests, 0);
  assert.equal(requests.length, 1);
  requests[0].resolve(`<!doctype html><html><body>
    <div id="thread-refresh-target" data-fragment-md5="fresh">
      <div class="post reply you" id="reply_1" data-fragment-version="owned"><span class="own_post">(You)</span></div>
      <div class="post reply" id="reply_2" data-fragment-version="stable"></div>
    </div>
  </body></html>`);
  assert.notEqual(dom.window.document.getElementById("reply_1"), oldChanged);
  assert.equal(dom.window.document.getElementById("reply_2"), oldUnchanged);
  assert.ok(observer.takeRecords().every((record) => !Array.from(record.removedNodes).includes(oldUnchanged)));
  assert.ok(dom.window.document.querySelector("#reply_1 .own_post"));
  dom.window.close();
});

for (const {pageKind, name, markup, playing, visible} of [
  {pageKind: "index", name: "a queued image", markup: '<a data-live-media-active><img class="full-image"></a>'},
  {pageKind: "thread", name: "an iframe", markup: '<iframe title="Embed"></iframe>'},
  {pageKind: "index", name: "an external object", markup: '<object data="/fixture.bin"></object>'},
  {pageKind: "thread", name: "audio playing without a layout box", markup: '<audio></audio>', playing: true},
  {pageKind: "thread", name: "a paused but open video", markup: '<video></video>', visible: true}
]) {
  test(`${pageKind} defers a response if ${name} opens after the request starts`, async (t) => {
    const {dom, requests} = await setup({pageKind});
    t.after(() => dom.window.close());
    const {document} = dom.window;
    const targetId = pageKind === "thread" ? "thread-refresh-target" : "board-refresh-target";
    const target = document.getElementById(targetId);
    const oldest = await waitForRequest(requests, 0);

    const owner = pageKind === "thread" ? document.getElementById("reply_1") : target;
    owner.insertAdjacentHTML("beforeend", markup);
    const media = owner.lastElementChild;
    let shown = visible;
    if (visible) media.getClientRects = () => shown ? [{}] : [];
    if (playing) Object.defineProperty(media, "paused", {value: false});
    oldest.resolve(`<div id="${targetId}" data-fragment-md5="obsolete"></div>`);
    assert.equal(document.getElementById(targetId), target);
    assert.equal(target.dataset.fragmentMd5, "current");
    assert.equal(media.isConnected, true);
    await delay(25);
    assert.equal(requests.length, 1);

    if (visible) shown = false;
    else media.remove();
    const newest = await waitForRequest(requests, 1);
    assert.equal(newest.options.headers["If-None-Match"], '"current"');
    newest.resolve(`<div id="${targetId}" data-fragment-md5="fresh"></div>`);
    assert.equal(document.getElementById(targetId).dataset.fragmentMd5, "fresh");
  });
}

test("the thread updater leaves media outside the refreshed replies alone", async (t) => {
  const {dom, requests} = await setup({pageKind: "thread", configureWindow(window) {
    window.document.body.insertAdjacentHTML("afterbegin", '<iframe id="op-player" title="OP embed"></iframe>');
  }});
  t.after(() => dom.window.close());
  const iframe = dom.window.document.getElementById("op-player");
  const playerWindow = iframe.contentWindow;
  const request = await waitForRequest(requests, 0);
  request.resolve('<div id="thread-refresh-target" data-fragment-md5="fresh"></div>');
  assert.equal(dom.window.document.getElementById("thread-refresh-target").dataset.fragmentMd5, "fresh");
  assert.equal(iframe.contentWindow, playerWindow);
});

test("thread refreshes defer until an unsuccessful post attempt clears", async () => {
  const {dom, requests} = await setup({pageKind: "thread"});
  const $ = dom.window.jQuery;
  const form = dom.window.document.querySelector("form[data-post-form]");

  await delay(25);
  assert.equal(requests.length, 1);

  $(form).data("ajax-posting", true);
  $(dom.window.document).trigger("ajax_before_post", [new dom.window.FormData(), form]);
  assert.equal(requests[0].aborted, true);

  await delay(25);
  assert.equal(requests.length, 1);

  $(form).removeData("ajax-posting");
  await waitForRequest(requests, 1);
  assert.equal(requests.length, 2);
  dom.window.close();
});

test("local insertion and refresh announce the same reply once", t => {
  const dom = new JSDOM("<div id='reply_5'></div>", {runScripts: "outside-only"});
  t.after(() => dom.window.close());
  const w = dom.window;
  w.eval(liveContentSource);
  const replies = [];
  w.EirinchanFrontend = {dispatchNewPost: node => replies.push(node.id)};
  const post = w.document.getElementById("reply_5");
  w.EirinchanLiveContent.refreshReply(post, true);
  w.EirinchanLiveContent.announce(post);
  assert.deepEqual(replies, ["reply_5"]);
});
