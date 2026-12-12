import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import test from "node:test";
import {JSDOM} from "jsdom";
const source = path => readFile(new URL("../../" + path, import.meta.url), "utf8");
const jquery = await source("priv/static/js/jquery.min.js");
const ajax = await source("assets/js/ajax.js");

async function setup(t, names = ["cover.png"]) {
  const dom = new JSDOM(`<meta name="csrf-token" content="synthetic">
    <form data-post-form data-file-selector-enhanced="true">
    <input name="board" value="test"><textarea name="body">Draft</textarea>
    <input name="user_flag" value="country"><input type="submit" value="Post"></form>`,
    {url:"https://example.test/test/", runScripts:"outside-only"});
  t.after(() => dom.window.close());
  const w = dom.window, requests = [], alerts = [];
  w.eval(jquery);
  w._ = s => s;
  w.alert = s => alerts.push(s);
  w.jQuery.ajax = opts => requests.push(opts);
  w.eval(ajax);
  await new Promise(resolve => w.jQuery(resolve));
  const form = w.jQuery("form");
  form.data("file-selector-input-name", "files[]");
  form.data("file-selector-files", names.map(n => new w.File(["data"], n)));
  return {form, requests, alerts};
}

test("upload denial sends no files, keeps draft and unlocks submission", async t => {
  const {form, requests, alerts} = await setup(t);
  form.trigger("submit").trigger("submit");
  assert.equal(requests.length, 1);
  assert.equal(requests[0].url, "/api/post/check");
  assert.equal(requests[0].data.image, true);
  assert.doesNotMatch(JSON.stringify(requests[0].data), /Draft|cover.png|files/);
  requests[0].error({status:403, responseJSON:{error:"Wait for image access."}});
  assert.deepEqual(alerts, ["Wait for image access."]);
  assert.equal(requests.length, 1);
  assert.equal(form.find("textarea").val(), "Draft");
  assert.equal(form.find(":submit").prop("disabled"), false);
  assert.equal(form.data("file-selector-files").length, 1);
});

test("only approval dispatches the exact checked files, including mixed batches", async t => {
  const {form, requests} = await setup(t, ["a.webm", "b.PNG"]);
  form.trigger("submit");
  assert.equal(requests[0].data.multi_op, true);
  assert.equal(requests[0].data.image, true);
  requests[0].success({allowed:true});
  assert.equal(requests.length, 2);
  assert.equal(requests[1].url, "/api/post");
  assert.deepEqual(requests[1].data.getAll("files[]").map(f => f.name).join(","), "a.webm,b.PNG");
});

test("authentication uses a plain alert without HTML or extra actions", async t => {
  const {form, requests, alerts} = await setup(t);
  form.trigger("submit");
  requests[0].error({status:403, responseJSON:{error_code:"ipaccess", error:"<a>auth</a>"}});
  assert.deepEqual(alerts, ["Authentication is required before this post can be submitted."]);
  assert.equal(requests.length, 1);
});
