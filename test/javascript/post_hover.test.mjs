import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {JSDOM} from "jsdom";

const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const jquerySource = await readFile(path.join(projectRoot, "priv/static/js/jquery.min.js"), "utf8");
const postHoverSource = await readFile(
  path.join(projectRoot, "assets/js/post-hover.js"),
  "utf8"
);

function postFragment({board, id, kind}) {
  return `<div class="post ${kind}" data-board="${board}" data-quote-preview="${id}">
    <p class="intro">No. ${id}</p>
    <div class="files">
      <img class="post-image" data-media-owner="${kind}" src="/${board}/thumb/${id}.png">
    </div>
    <div class="body">Post body</div>
  </div>`;
}

async function hoverPreview({quote, response, deferred = false}) {
  const dom = new JSDOM(
    `<!doctype html>
      <html>
        <body>
          <form name="postcontrols"></form>
          <form name="post"><input name="board" value="bant"></form>
          <div class="thread" id="thread_392885" data-board="bant">
            <div class="post reply" id="reply_392885">
              <div class="body">${quote}</div>
            </div>
          </div>
        </body>
      </html>`,
    {runScripts: "outside-only", url: "https://example.test/bant/res/392885.html"}
  );

  const {window} = dom;
  window.eval(jquerySource);
  window.onReady = (callback) => callback();
  window.__ajaxCalls = [];
  window.jQuery.ajax = (request) => {
    window.__ajaxCalls.push(request);
    if (!deferred) request.success(response);
  };
  window.eval(postHoverSource);

  const link = window.document.getElementById("quote");
  window.jQuery(link).trigger(
    window.jQuery.Event("mouseenter", {pageX: 100, pageY: 100})
  );
  await new Promise((resolve) => window.setTimeout(resolve, 0));
  return window;
}

test("cross-board opening-post hover includes its files", async () => {
  const window = await hoverPreview({
    quote:
      '<a id="quote" href="/archive/res/6759.html#6759">&gt;&gt;&gt;/archive/6759</a>',
    response: postFragment({board: "archive", id: "6759", kind: "op"})
  });

  const preview = window.document.getElementById("post-hover-6759");
  assert.equal(window.__ajaxCalls.length, 1, "hover should fetch just the target post");
  assert.ok(preview, "preview should be created");
  assert.equal(window.__ajaxCalls[0].url, "/archive/res/preview/6759");
  assert.equal(window.document.getElementById("quote").getAttribute("href"), "/archive/res/6759.html#6759");
  assert.equal(window.document.querySelectorAll(".thread").length, 1);
  assert.ok(
    preview.querySelector('.files .post-image[data-media-owner="op"]'),
    "preview should retain OP media"
  );

  const quote = window.document.getElementById("quote");
  window.jQuery(quote).trigger("mouseleave");
  window.jQuery(quote).trigger(
    window.jQuery.Event("mouseenter", {pageX: 100, pageY: 100})
  );

  await new Promise((resolve) => window.setTimeout(resolve, 0));
  assert.equal(window.__ajaxCalls.length, 1, "cached hovers should not refetch the post");
  assert.ok(
    window.document.querySelector(
      '#post-hover-6759 .files .post-image[data-media-owner="op"]'
    )
  );
  window.close();
});

test("same-board cross-thread opening-post hover includes its files", async () => {
  const window = await hoverPreview({
    quote:
      '<a id="quote" data-highlight-reply="392331" href="/bant/res/392331.html#392331">&gt;&gt;392331</a>',
    response: postFragment({board: "bant", id: "392331", kind: "op"})
  });

  const preview = window.document.getElementById("post-hover-392331");
  assert.equal(window.__ajaxCalls.length, 1, "hover should fetch just the target post");
  assert.ok(preview, "preview should be created");
  assert.ok(
    preview.querySelector('.files .post-image[data-media-owner="op"]'),
    "preview should retain OP media"
  );
  window.close();
});

test("fetched reply hover keeps reply media without borrowing OP media", async () => {
  const window = await hoverPreview({
    quote:
      '<a id="quote" href="/archive/res/6759.html#6760">&gt;&gt;&gt;/archive/6760</a>',
    response: postFragment({board: "archive", id: "6760", kind: "reply"})
  });

  const preview = window.document.getElementById("post-hover-6760");
  assert.ok(preview, "reply preview should be created");
  assert.equal(window.__ajaxCalls[0].url, "/archive/res/preview/6760");
  assert.ok(preview.querySelector('.post-image[data-media-owner="reply"]'));
  assert.equal(preview.querySelector('[data-media-owner="op"]'), null);
  window.close();
});

test("quote hover does not clear a poster-ID highlight", async () => {
  const window = await hoverPreview({
    quote:
      '<a id="quote" data-highlight-reply="392885" href="/bant/res/392885.html#392885">&gt;&gt;392885</a>',
    response: ""
  });

  const post = window.document.getElementById("reply_392885");
  const quote = window.document.getElementById("quote");
  assert.equal(window.__ajaxCalls.length, 0);
  post.classList.add("poster-id-highlighted", "highlighted");

  window.jQuery(quote).trigger("mouseleave");
  assert.equal(post.classList.contains("highlighted"), true);
  window.close();
});

test("simultaneous hovers share a request and a departed hover does not reopen", async () => {
  const window = await hoverPreview({
    quote: `<a id="quote" href="/bant/res/280.html#281">&gt;&gt;281</a>
      <a id="other" href="/bant/res/280+50.html#281">&gt;&gt;281</a>`,
    deferred: true
  });
  const $ = window.jQuery;

  $("#quote").trigger("mouseleave");
  $("#other").trigger($.Event("mouseenter", {pageX: 100, pageY: 100}));
  $("#other").trigger("mouseleave");
  assert.equal(window.__ajaxCalls.length, 1);
  window.__ajaxCalls[0].success(postFragment({board: "bant", id: "281", kind: "reply"}));
  await new Promise((resolve) => window.setTimeout(resolve, 0));
  assert.equal(window.document.querySelector(".post-hover"), null);
  assert.equal(window.document.querySelectorAll(".post").length, 1);

  $("#other").trigger($.Event("mouseenter", {pageX: 100, pageY: 100}));
  await new Promise((resolve) => window.setTimeout(resolve, 0));
  assert.equal(window.__ajaxCalls.length, 1);
  assert.ok(window.document.querySelector("#post-hover-281"));
  window.close();
});

test("an interstitial or mismatched fragment is discarded and can be retried", async () => {
  const window = await hoverPreview({
    quote: '<a id="quote" href="/bant/res/280.html#281">&gt;&gt;281</a>',
    response: postFragment({board: "archive", id: "281", kind: "reply"})
  });
  const $ = window.jQuery;

  assert.equal(window.document.querySelector(".post-hover"), null);
  $("#quote").trigger("mouseleave");
  $("#quote").trigger($.Event("mouseenter", {pageX: 100, pageY: 100}));
  await new Promise((resolve) => window.setTimeout(resolve, 0));
  assert.equal(window.__ajaxCalls.length, 2);
  assert.equal(window.document.querySelector(".post-hover"), null);
  window.close();
});
