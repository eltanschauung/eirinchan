import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import test from "node:test";
import {JSDOM} from "jsdom";

const script = await readFile(new URL("../../assets/js/auth-redirect.js", import.meta.url), "utf8");

test("auth keeps one masked field through failure, retry and success", async t => {
  const dom = new JSDOM(`<form id="auth-form" action="/door" method="post">
    <input type="hidden" name="_csrf_token" value="token">
    <input type="password" name="access_code"><button>Enter</button>
  </form><p id="auth-status"></p><a id="auth-continue" hidden></a>`,
    {url: "https://example.test/door", runScripts: "outside-only"});
  const w = dom.window;
  t.after(() => w.close());
  const form = w.document.forms[0], code = form.querySelector("[type=password]");
  const button = form.querySelector("button"), requests = [];
  let reply;
  w.fetch = async (url, options) => {
    requests.push({url, options});
    return {ok: reply.status === 200, status: reply.status, json: async () => reply};
  };
  w.eval(script);
  assert.equal(code.readOnly, true);
  assert.equal(code.name, "");
  code.focus();
  assert.equal(code.readOnly, false);
  code.value = "incorrect";
  reply = {status: 422, error: "Invalid password."};
  form.requestSubmit();
  form.requestSubmit();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(requests.length, 1);
  const {url, options} = requests[0];
  assert.equal(url, "https://example.test/door");
  assert.equal(options.body.get("_csrf_token"), "token");
  assert.equal(options.body.get("password"), "incorrect");
  assert.equal(code.value, "");
  assert.equal(w.document.activeElement, code);
  assert.equal(w.document.querySelector("#auth-status").textContent, reply.error);
  assert.equal(button.disabled, false);
  code.value = "retry";
  reply = {status: 200, redirect: "/board/"};
  form.requestSubmit();
  await new Promise(resolve => setImmediate(resolve));
  assert.equal(code.value, "");
  assert.equal(button.disabled, true);
  assert.equal(w.document.querySelector("#auth-continue").href, "https://example.test/board/");
  assert.equal(w.document.querySelector("#auth-continue").hidden, false);
});
