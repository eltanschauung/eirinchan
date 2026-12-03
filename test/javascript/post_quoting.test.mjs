import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import test from "node:test";
import {JSDOM} from "jsdom";

const quoteSource = await readFile(new URL("../../assets/js/post-quoting.js", import.meta.url), "utf8");
const mainSource = await readFile(new URL("../../priv/static/main.js", import.meta.url), "utf8");
const transferKey = "eirinchan:pending-quote";
const destination = "https://example.test/bant/res/101.html#q102";

function post(id, body, mode) {
  return `<div class="post reply" id="reply_${id}">
    <p class="intro">
      <a id="${id}"></a><a href="/bant/res/101.html#${id}" data-highlight-reply="${id}">No.</a>
      <a href="/bant/res/101.html#q${id}" data-cite-reply="${id}" data-cite-mode="${mode}"><span>${id}</span></a>
    </p>
    <div class="body">${body}</div>
  </div>`;
}

function setup(t, {board = false, url, transfer, draft} = {}) {
  const mode = board ? "navigate" : "inline";
  const dom = new JSDOM(`<!doctype html><html><body>
    ${board ? '<form id="new-thread-form"><textarea data-post-body></textarea></form>' : `
    <form name="post" data-post-form data-thread-reply-form data-remember-stuff>
      <textarea id="body" name="body" data-post-body></textarea>
    </form>`}
    ${post(102, "<strong>First line</strong><br><br>second &amp; last", mode)}
    ${post(103, "First line", mode)}
  </body></html>`, {
    runScripts: "outside-only",
    pretendToBeVisual: true,
    url: url || (board ? "https://example.test/bant/" : "https://example.test/bant/res/101.html")
  });
  t.after(() => dom.window.close());
  const {window} = dom;
  const {document} = window;
  window.Element.prototype.scrollIntoView = () => {};
  if (transfer) window.sessionStorage.setItem(transferKey, transfer);
  if (draft) document.querySelector("textarea").value = draft;
  window.eval(quoteSource);
  window.eval(mainSource);
  document.dispatchEvent(new window.Event("DOMContentLoaded", {bubbles: true}));

  function select(selector) {
    const range = document.createRange();
    range.selectNodeContents(document.querySelector(selector));
    window.getSelection().removeAllRanges();
    window.getSelection().addRange(range);
  }

  function click(selector, {collapse = false, ctrlKey = false} = {}) {
    const element = document.querySelector(selector);
    element.dispatchEvent(new window.MouseEvent("pointerdown", {bubbles: true, button: 0}));
    if (collapse) window.getSelection().removeAllRanges();
    const event = new window.MouseEvent("click", {bubbles: true, cancelable: true, detail: 1, ctrlKey});
    let handled;
    window.addEventListener("click", () => {
      handled = event.defaultPrevented;
      event.preventDefault(); // In jsdom, keep the test in this document for navigation assertions.
    }, {once: true});
    element.dispatchEvent(event);
    return handled;
  }

  return {window, document, select, click, field: document.querySelector("textarea")};
}

test("quotes one post's multiline selection once even when the click collapses it", (t) => {
  const {field, document, select, click} = setup(t, {draft: "Draft\nReplace this\nKeep this"});
  field.setSelectionRange(6, 19);
  let inputCount = 0;
  field.addEventListener("input", () => inputCount++);
  select("#reply_102 .body");
  assert.equal(click("#reply_102 [data-cite-reply] span", {collapse: true}), true);
  const beforeCaret = "Draft\n>>102\n>First line\n>\n>second & last\n";
  assert.equal(field.value, beforeCaret + "Keep this");
  assert.equal(field.selectionStart, beforeCaret.length);
  assert.equal(document.activeElement, field);
  assert.equal(inputCount, 1);
});

test("identical text selected in another post does not get quoted", (t) => {
  const {field, select, click} = setup(t);
  select("#reply_103 .body");
  click("#reply_102 [data-cite-reply]");
  assert.equal(field.value, ">>102\n");
});

test("a post inserted after initialization quotes into the open quick reply", (t) => {
  const {field, document, select, click} = setup(t);
  field.removeAttribute("id");
  document.body.insertAdjacentHTML("beforeend", `${post(104, "New post", "inline")}
    <form id="quick-reply"><textarea id="body" name="body"></textarea></form>`);
  select("#reply_104 .body");
  click("#reply_104 [data-highlight-reply]");
  const quick = document.querySelector("#quick-reply textarea");
  assert.equal(quick.value, ">>104\n>New post\n");
  assert.equal(document.activeElement, quick);
});

test("board quote links carry selected text to the target thread and preserve its draft", (t) => {
  const board = setup(t, {board: true});
  board.select("#reply_102 strong");
  assert.equal(board.click("#reply_102 [data-cite-reply]", {collapse: true}), false);
  assert.equal(board.field.value, "");
  const transfer = board.window.sessionStorage.getItem(transferKey);
  assert.equal(JSON.parse(transfer).href, destination);

  const thread = setup(t, {url: destination, transfer, draft: "Existing reply"});
  assert.equal(thread.field.value, "Existing reply\n>>102\n>First line\n");
  assert.equal(thread.window.sessionStorage.getItem(transferKey), null);
  assert.equal(thread.window.location.hash, "#102");
  thread.window.dispatchEvent(new thread.window.Event("hashchange"));
  assert.equal(thread.field.value, "Existing reply\n>>102\n>First line\n");
});

test("ordinary and modified quote links do not reuse unrelated selected text", (t) => {
  const board = setup(t, {board: true});
  board.select("#reply_102 .body");
  assert.equal(board.click("#reply_102 [data-cite-reply]", {ctrlKey: true}), false);
  assert.equal(board.window.sessionStorage.getItem(transferKey), null);

  const thread = setup(t, {url: destination, transfer: JSON.stringify({href: destination + "0", text: "unrelated"})});
  assert.equal(thread.field.value, ">>102\n");
});
