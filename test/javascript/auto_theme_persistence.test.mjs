import assert from "node:assert/strict";
import {readFile} from "node:fs/promises";
import path from "node:path";
import test from "node:test";
import {fileURLToPath} from "node:url";
import {JSDOM} from "jsdom";

const projectRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");
const mainSource = await readFile(path.join(projectRoot, "priv/static/main.js"), "utf8");

const preferenceSource = await readFile(path.join(projectRoot, "priv/static/js/theme-preference.js"), "utf8");

async function autoThemeWindow() {
  const dom = new JSDOM(
    `<!doctype html><html><head>
      <meta name="color-scheme" content="light dark">
      <meta name="eirinchan:selected-style" content="Yotsuba">
      <link id="stylesheet" rel="stylesheet" href="/stylesheets/yotsuba.css"
        media="(prefers-color-scheme: light)"
        data-auto-theme-light-name="yotsuba" data-auto-theme-light-label="Yotsuba"
        data-auto-theme-light-href="/stylesheets/yotsuba.css"
        data-auto-theme-dark-name="tomorrow" data-auto-theme-dark-label="Tomorrow"
        data-auto-theme-dark-href="/stylesheets/tomorrow.css">
      <link rel="stylesheet" href="/stylesheets/tomorrow.css"
        media="(prefers-color-scheme: dark)" data-auto-theme-alternate>
    </head><body data-stylesheet="yotsuba.css"></body></html>`,
    {runScripts: "outside-only", url: "https://example.test/bant/"}
  );
  const {window} = dom;

  window.EirinchanRuntime = {};
  window.board_name = "bant";
  const preference = new window.EventTarget();
  preference.matches = true;
  window.matchMedia = () => preference;
  window.stylesheets_board = true;
  window.styles = {
    Yotsuba: {name: "yotsuba", uri: "/stylesheets/yotsuba.css"},
    Tomorrow: {name: "tomorrow", uri: "/stylesheets/tomorrow.css"}
  };
  window.styleThemeNames = {Yotsuba: "yotsuba", Tomorrow: "tomorrow"};
  window.eval(preferenceSource);
  window.eval(mainSource);
  window.document.dispatchEvent(new window.Event("DOMContentLoaded", {bubbles: true}));
  await new Promise((resolve) => window.setTimeout(resolve, 0));
  return window;
}

test("an automatic dark default is not saved as an explicit theme", async () => {
  const window = await autoThemeWindow();

  assert.equal(window.localStorage.getItem("stylesheet"), null);
  assert.equal(window.localStorage.getItem("board_stylesheets"), null);
  assert.equal(window.document.cookie.includes("theme="), false);
  assert.equal(window.document.cookie.includes("board_themes="), false);
});

test("desktop preference changes update the active link without rewriting stylesheet URLs", async () => {
  const window = await autoThemeWindow();
  const {document} = window;

  assert.equal(document.querySelector("#stylesheet").getAttribute("href"), "/stylesheets/tomorrow.css");
  assert.equal(document.querySelector("#stylesheet").media, "(prefers-color-scheme: dark)");
  assert.equal(document.body.dataset.stylesheet, "tomorrow.css");

  const preference = window.matchMedia();
  preference.matches = false;
  preference.dispatchEvent(new window.Event("change"));

  assert.equal(document.querySelector("#stylesheet").getAttribute("href"), "/stylesheets/yotsuba.css");
  assert.equal(document.querySelector("#stylesheet").media, "(prefers-color-scheme: light)");
  assert.equal(document.querySelector("[data-auto-theme-alternate]").getAttribute("href"), "/stylesheets/tomorrow.css");
  assert.equal(document.body.dataset.stylesheet, "yotsuba.css");
  assert.match(document.cookie, /(?:^|; )eirinchan_color_scheme=light(?:;|$)/);
});

test("a later explicit style selection is still persisted", async () => {
  const window = await autoThemeWindow();

  window.changeStyle("Yotsuba");
  await new Promise((resolve) => window.setTimeout(resolve, 0));

  assert.equal(window.document.querySelectorAll("link[rel=stylesheet]").length, 1);
  assert.equal(window.document.querySelector("#stylesheet").media, "");
  assert.equal(window.__eirinchanAutoTheme, undefined);
  const preference = window.matchMedia();
  preference.dispatchEvent(new window.Event("change"));
  assert.equal(window.document.querySelector("#stylesheet").getAttribute("href"), "/stylesheets/yotsuba.css");

  assert.equal(window.localStorage.getItem("stylesheet"), "yotsuba");
  assert.equal(window.localStorage.getItem("board_stylesheets"), '{"bant":"yotsuba"}');
  assert.match(window.document.cookie, /(?:^|; )theme=yotsuba(?:;|$)/);
  assert.match(window.document.cookie, /(?:^|; )board_themes=/);
});

test("a non-board page does not persist its server fallback", async () => {
  const window = await autoThemeWindow();

  delete window.__eirinchanAutoTheme;
  delete window.board_name;
  window.localStorage.clear();
  window.document.cookie = "theme=; Max-Age=0; path=/";
  window.document.cookie = "board_themes=; Max-Age=0; path=/";
  window.selectedstyle = "Yotsuba";
  window.document.body.dataset.stylesheet = "yotsuba.css";
  window.ready();

  assert.equal(window.localStorage.getItem("stylesheet"), null);
  assert.equal(window.localStorage.getItem("board_stylesheets"), null);
  assert.equal(window.document.cookie.includes("theme="), false);
  assert.equal(window.document.cookie.includes("board_themes="), false);
});

test("an explicit non-board selection stays global", async () => {
  const window = await autoThemeWindow();

  delete window.board_name;
  window.localStorage.clear();
  window.document.cookie = "board_themes=; Max-Age=0; path=/";
  window.changeStyle("Yotsuba");

  assert.equal(window.localStorage.getItem("stylesheet"), "yotsuba");
  assert.equal(window.localStorage.getItem("board_stylesheets"), null);
  assert.equal(window.document.cookie.includes("board_themes="), false);
});
