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
  assert.equal(requests[0].data.image_count, 1);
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
  assert.equal(requests[0].data.image_count, 1);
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

for (const [description, files, rules, error] of [
  ["blank post", [], {}, /comment/],
  ["required caption", ["cover.png"], {force_body_op:true}, /comment/],
  ["sample", ["P0_MASTER.jpg"], {reject_sample_filenames:true}, /sample/],
  ["file extension", ["clip.mp4"], {allowed_ext_files_op:[".png"]}, /extensions/],
  ["batch size", ["a.png","b.png"], {max_filesize:7,multiimage_method:"split"}, /Combined/],
  ["user flag", ["a.png"], {user_flag:true,multiple_flags:true}, /flag codes/]
]) {
  test("rejects invalid " + description + " before sending any request", async t => {
    const {form, requests, alerts} = await setup(t, files);
    form.attr("data-post-rules", JSON.stringify(rules));
    if (/comment/.test(error.source)) form.find("textarea").val("  ");
    if (rules.user_flag) {
      form[0].ownerDocument.head.insertAdjacentHTML("beforeend",
        '<meta name="eirinchan:user-flag-allowed-values" content=\'["country"]\'>');
      form.find("[name=user_flag]").val("country,bogus");
    }
    form.trigger("submit");
    assert.equal(requests.length, 0);
    assert.match(alerts[0], error);
    assert.equal(form.find(":submit").prop("disabled"), false);
  });
}

test("reply eligibility includes the target and image count without the files", async t => {
  const {form, requests} = await setup(t, ["one.png", "two.jpg", "clip.webm"]);
  form.append('<input name="thread" value="123">');
  form.trigger("submit");
  assert.equal(requests[0].data.thread, "123");
  assert.equal(requests[0].data.image_count, 2);
  assert.equal(requests[0].data.multi_op, false);
  assert.doesNotMatch(JSON.stringify(requests[0].data), /png|jpg|webm/);
});

test("feedback does not send unused attachments", async t => {
  const {form, requests, alerts} = await setup(t);
  form.find("textarea").val("/feedback draft");
  form.trigger("submit");
  assert.equal(requests.length, 0);
  assert.deepEqual(alerts, ["Feedback does not accept attachments."]);
});

for (const stage of ["check", "post"]) {
  test("CSRF refresh during " + stage + " holds the form lock and retries only the original submission", async t => {
    const {form, requests, alerts} = await setup(t);
    const w = form[0].ownerDocument.defaultView;
    const refresh = w.jQuery.Deferred();
    w.jQuery.ajax = opts => {
      requests.push(opts);
      if (opts.url === "/csrf-token") return refresh.promise();
    };

    form.trigger("submit");
    if (stage === "post") requests[0].success({allowed:true});
    const rejected = requests.at(-1);
    const stale = {status:403, responseJSON:{csrf:true, error:"Expired token"}};
    rejected.error(stale);
    rejected.complete?.();
    assert.equal(requests.at(-1).url, "/csrf-token");
    const count = requests.length;
    form.find("textarea").val("Next draft");
    form.data("file-selector-files", [new w.File(["new"], "later.jpg")]);
    form.trigger("submit");
    assert.equal(requests.length, count);
    const retried = new Promise(resolve => {
      const ajax = w.jQuery.ajax;
      w.jQuery.ajax = opts => { ajax(opts); resolve(opts); };
    });
    refresh.resolve({csrf_token:"fresh"});
    const check = await retried;
    assert.equal(check.url, "/api/post/check");
    assert.equal(check.headers["X-CSRF-Token"], "fresh");
    check.success({allowed:true});
    const retry = requests.at(-1);
    assert.equal(retry.data.get("_csrf_token"), "fresh");
    assert.equal(retry.data.get("body"), "Draft");
    assert.equal(retry.data.get("files[]").name, "cover.png");
    retry.error(stale);
    assert.equal(requests.at(-1), retry);
    assert.deepEqual(alerts, ["Expired token"]);
    assert.equal(form.find("textarea").val(), "Next draft");
    assert.equal(form.find(":submit").prop("disabled"), false);
    assert.equal(form.data("ajax-posting"), undefined);
  });
}

test("successful inline replies preserve edits made while posting and ignore script elements", async t => {
  const {form, requests} = await setup(t, []);
  const w = form[0].ownerDocument.defaultView;
  w.requestAnimationFrame = () => {};
  form.append('<input name="thread" value="42">');
  form.after('<div id="thread-refresh-target"></div>');
  form.trigger("submit");
  form.find("textarea").val("Next draft");
  requests[0].success({id:43, redirect:"/test/res/42.html#43",
    html:'<div class="post reply" id="reply_43"><script>window.unexpected = true;</script></div>'});
  assert.equal(w.document.querySelectorAll("#reply_43").length, 1);
  assert.equal(w.document.querySelectorAll("#reply_43 script").length, 0);
  assert.equal(form.find("textarea").val(), "Next draft");
  assert.equal(form.data("ajax-posting"), undefined);
});
