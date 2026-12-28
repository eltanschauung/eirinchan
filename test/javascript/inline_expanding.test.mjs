import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {JSDOM} from "jsdom";

const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const jquerySource = await readFile(
  path.join(projectRoot, "priv/static/js/jquery.min.js"),
  "utf8"
);
const inlineExpandingSource = await readFile(
  path.join(projectRoot, "assets/js/inline-expanding.js"),
  "utf8"
);

async function inlineExpandingWindow(maxImages) {
  const links = [1, 2, 3]
    .map(
      (id) =>
        `<a id="image-${id}" href="/src/${id}.png" data-inline-expandable="true">` +
        `<img class="post-image" src="/thumb/${id}.png"></a>`
    )
    .join("");

  const dom = new JSDOM(
    `<!doctype html><html><body><div id="thread_1"><div class="post">${links}</div></div></body></html>`,
    {runScripts: "outside-only", url: "https://example.test/bant/res/1.html"}
  );
  const {window} = dom;

  window.EirinchanRuntime = {inlineExpandMax: maxImages};
  Object.defineProperty(window.HTMLImageElement.prototype, "naturalWidth", {
    configurable: true,
    get() {
      return 100;
    }
  });

  window.eval(jquerySource);
  window.eval(inlineExpandingSource);
  window.document.dispatchEvent(new window.Event("DOMContentLoaded", {bubbles: true}));
  await new Promise((resolve) => window.setTimeout(resolve, 0));
  return window;
}

function click(window, id) {
  window.document.getElementById(id).dispatchEvent(
    new window.MouseEvent("click", {
      bubbles: true,
      cancelable: true,
      button: 0
    })
  );
}

test("server concurrency queues full image downloads without adding an option", async () => {
  const window = await inlineExpandingWindow(2);

  click(window, "image-1");
  click(window, "image-2");
  click(window, "image-3");

  assert.ok(window.document.querySelector("#image-1 .full-image").hasAttribute("src"));
  assert.ok(window.document.querySelector("#image-2 .full-image").hasAttribute("src"));
  assert.equal(window.document.querySelector("#image-3 .full-image").hasAttribute("src"), false);
  assert.equal(window.document.getElementById("image-3").dataset.liveMediaActive, "true");
  assert.equal(window.document.getElementById("inline-expand-max"), null);

  window.document
    .querySelector("#image-1 .full-image")
    .dispatchEvent(new window.Event("load"));
  await new Promise((resolve) => window.setTimeout(resolve, 0));

  assert.ok(window.document.querySelector("#image-3 .full-image").hasAttribute("src"));
  click(window, "image-3");
  assert.equal(window.document.getElementById("image-3").hasAttribute("data-live-media-active"), false);
});

test("zero disables the concurrency cap", async () => {
  const window = await inlineExpandingWindow(0);

  click(window, "image-1");
  click(window, "image-2");
  click(window, "image-3");

  assert.equal(window.document.querySelectorAll(".full-image[src]").length, 3);
});

test("left click animates from thumbnail width after load and collapse cancels it", async () => {
  const window = await inlineExpandingWindow(1);
  const thumb = window.document.querySelector("#image-1 .post-image");
  thumb.getBoundingClientRect = () => ({width: 120, left: 25, top: 45});
  click(window, "image-1");
  const full = window.document.querySelector("#image-1 .full-image");
  full.getBoundingClientRect = () => ({width: 640, left: 20, top: 30});
  let cancelled = false;
  let animation;
  full.animate = (frames, options) => {
    animation = {frames, options};
    return {cancel() { cancelled = true; }};
  };
  assert.equal(full.style.display, "none");
  full.dispatchEvent(new window.Event("load"));
  assert.equal(animation.options.duration, 100);
  assert.equal(animation.frames[0].transform, "translate(5px, 15px) scale(0.1875)");
  assert.equal(animation.frames[1].transform, "none");
  assert.ok(animation.frames.every(frame => frame.transformOrigin === "top left" && !("width" in frame)));
  click(window, "image-1");
  assert.ok(cancelled);
  assert.equal(thumb.style.display, "");

  window.matchMedia = () => ({matches: true});
  animation = null;
  click(window, "image-1");
  full.dispatchEvent(new window.Event("load"));
  assert.equal(animation, null);
  assert.equal(full.style.display, "");
  window.close();
});

test("failed or cancelled downloads release the next image and ignore late loads", async () => {
  const window = await inlineExpandingWindow(1);
  const full = id => window.document.querySelector("#image-" + id + " .full-image");
  for (const id of [1, 2, 3]) click(window, "image-" + id);
  full(1).dispatchEvent(new window.Event("error"));
  assert.equal(full(1).hasAttribute("src"), false);
  assert.ok(full(2).hasAttribute("src"));
  click(window, "image-2");
  full(2).dispatchEvent(new window.Event("load"));
  assert.equal(full(2).style.display, "none");
  assert.ok(full(3).hasAttribute("src"));
  window.close();
});

test("disabled smooth enlargement reveals the full image immediately", async t => {
  const window = await inlineExpandingWindow(1);
  t.after(() => window.close());
  window.localStorage.setItem("smoothImageEnlarge", "false");
  const thumb = window.document.querySelector("#image-1 .post-image");
  thumb.getBoundingClientRect = () => ({width: 120});
  click(window, "image-1");
  const full = window.document.querySelector("#image-1 .full-image");
  full.getBoundingClientRect = () => ({width: 640});
  let animated = false;
  full.animate = () => { animated = true; };
  full.dispatchEvent(new window.Event("load"));
  assert.equal(full.style.display, "");
  assert.equal(animated, false);
});
