import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import test from "node:test";
import {JSDOM} from "jsdom";

const scripts = await Promise.all([
  "js/user-flag-preference.js", "js/runtime-config.js", "main.js",
  "js/jquery.min.js", "js/quick-reply.js"
].map(file => readFile(new URL("../../priv/static/" + file, import.meta.url), "utf8")));

function setup(t, saved = {}) {
  const fields = '<input name="name"><input name="email"><input name="password">' +
    '<input name="user_flag" value="country"><textarea name="body"></textarea>';
  const dom = new JSDOM(`<!doctype html><html><head>
    <meta name="eirinchan:board-name" content="test">
    <meta name="eirinchan:user-flag-mode" content="multi">
    <meta name="eirinchan:user-flag-allowed-values" content='["country","us","jp"]'>
    </head><body><div class="banner"></div>
    <form name="post" data-post-form data-remember-stuff>${fields}</form>
    <template id="quick-reply-template">
      <form id="quick-reply" name="post" data-post-form data-quick-reply-form>
        <table class="postForm"><tbody><tr><td>${fields.replace('name="password"', 'name="password" type="hidden"')}</td></tr></tbody></table>
      </form>
    </template><a href="#" id="link-quick-reply">Reply</a>
    <form name="postcontrols"><input name="password"></form></body></html>`,
    {url: "https://example.test/test/res/42.html", runScripts: "outside-only"});
  const {window} = dom;
  t.after(() => window.close());
  const {document, localStorage} = window;
  Object.defineProperty(document.documentElement, "clientWidth", {value: 1024});
  for (const [key, value] of Object.entries(saved)) localStorage.setItem(key, value);
  for (const script of scripts) window.eval(script);
  window.jQuery.fx.off = true;
  document.dispatchEvent(new window.Event("DOMContentLoaded"));
  document.querySelector("#link-quick-reply").click();
  const main = document.querySelector("[data-remember-stuff]").elements;
  const quick = document.querySelector("#quick-reply").elements;

  function edit(field, value, event = "input") {
    field.value = value;
    field.dispatchEvent(new window.Event(event, {bubbles: true}));
  }

  return {window, main, quick, edit, localStorage};
}

test("Quick Reply saves edits and explicit clears across navigation without submitting", t => {
  const {main, quick, edit, localStorage} = setup(t, {name: "Old"});
  assert.equal(quick.name.value, "Old");
  edit(quick.name, "New");
  assert.equal(main.name.value, "New");
  assert.equal(localStorage.name, "New");
  edit(quick.name, "");
  assert.equal(localStorage.getItem("name"), "");
  assert.equal(setup(t, {name: localStorage.name}).main.name.value, "");
});

test("editing one posting field cannot rewrite unrelated or invalid preferences", t => {
  const {main, quick, edit, localStorage} = setup(t, {flag_: "country,jp", email: "mail"});
  edit(main.user_flag, "country,incomplete");
  edit(main.name, "Alice ## Mod");
  assert.equal(localStorage.name, "Alice");
  assert.equal(localStorage.flag_, "country,jp");
  assert.equal(localStorage.email, "mail");
  edit(quick.user_flag, "us", "change");
  assert.equal(localStorage.flag_, "us");
  edit(quick.email, "sage");
  assert.equal(localStorage.getItem("email"), null);
  edit(main.password, "test-value");
  assert.equal(quick.password.value, "test-value");
  assert.equal(localStorage.password, "test-value");
  edit(main.name, "");
  assert.equal(quick.name.value, "");
  assert.equal(localStorage.name, "");
  assert.equal(localStorage.flag_, "us");
});

test("returning through browser history refreshes both forms without losing drafts", t => {
  const {window, main, quick, edit, localStorage} = setup(t, {name: "Old", email: "mail"});
  edit(quick.user_flag, "jp");
  edit(main.body, "unfinished");
  localStorage.setItem("name", "");
  localStorage.removeItem("email");
  localStorage.setItem("flag_", "country,us");
  window.dispatchEvent(new window.PageTransitionEvent("pageshow", {persisted: true}));
  for (const fields of [main, quick]) {
    assert.equal(fields.name.value, "");
    assert.equal(fields.email.value, "");
    assert.equal(fields.user_flag.value, "country,us");
    assert.equal(fields.body.value, "unfinished");
  }
});

test("explicitly empty names and flags survive reloads and unrelated form edits", t => {
  const {main, quick, edit, localStorage, window} = setup(t, {name: "Initial", flag_: "us"});
  edit(main.name, "Updated", "change");
  assert.equal(localStorage.name, "Updated");
  edit(main.name, "");
  edit(quick.user_flag, "");
  edit(quick.email, "mail");
  const other = window.document.createElement("form");
  other.innerHTML = '<input name="name">';
  window.document.body.append(other);
  edit(other.elements.name, "Unrelated");
  assert.equal(localStorage.name, "");
  assert.equal(localStorage.flag_, "");
  assert.match(window.document.cookie, /(?:^|; )eirinchan_user_flag=(?:;|$)/);
  const next = setup(t, {name: localStorage.name, flag_: localStorage.flag_, email: localStorage.email});
  for (const fields of [next.main, next.quick]) {
    assert.equal(fields.name.value, "");
    assert.equal(fields.user_flag.value, "");
    assert.equal(fields.email.value, "mail");
  }
});
