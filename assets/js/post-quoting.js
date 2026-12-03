(function (window, document) {
  "use strict";

  var citeLink = "a[data-cite-reply]";
  var transferKey = "eirinchan:pending-quote";
  var pressedQuote = null;

  function quoteTarget(link) {
    if (link.matches(citeLink)) return link;

    var number = link.getAttribute("data-highlight-reply");
    var cite = link.closest(".intro")?.querySelector(citeLink);
    return cite?.dataset.citeReply === number ? cite : null;
  }

  function selectedText(link) {
    var body = link.closest(".post")?.querySelector(":scope > .body");
    var selection = window.getSelection();
    if (!body || !selection || selection.isCollapsed || selection.rangeCount !== 1) return "";

    var range = selection.getRangeAt(0);
    if (!body.contains(range.startContainer) || !body.contains(range.endContainer)) return "";

    var contents = range.cloneContents();
    contents.querySelectorAll("br").forEach(function (breakNode) {
      breakNode.replaceWith(document.createTextNode("\n"));
    });
    return contents.textContent.replace(/\r\n?/g, "\n").trim();
  }

  function replyField() {
    return document.querySelector("#quick-reply textarea#body") ||
      document.querySelector("[data-thread-reply-form] textarea[data-post-body]");
  }

  function insertQuote(field, postId, text, fromLink) {
    var start = fromLink ? field.value.length : field.selectionStart;
    var end = fromLink ? start : field.selectionEnd;
    var prefix = start > 0 && field.value[start - 1] !== "\n" ? "\n" : "";
    var quoted = text ? text.split("\n").map(function (line) { return ">" + line; }).join("\n") + "\n" : "";

    field.setRangeText(prefix + ">>" + postId + "\n" + quoted, start, end, "end");
    field.dispatchEvent(new window.Event("input", {bubbles: true}));
    field.dispatchEvent(new window.Event("change", {bubbles: true}));
    if (window.jQuery) window.jQuery(window).trigger("cite", [postId, fromLink]);
    if (!fromLink) {
      var activeField = replyField() || field;
      activeField.setSelectionRange(field.selectionStart, field.selectionEnd);
      activeField.focus();
    }
  }

  function saveForNavigation(href, text) {
    try {
      if (text) window.sessionStorage.setItem(transferKey, JSON.stringify({href: href, text: text, expires: Date.now() + 300000}));
      else window.sessionStorage.removeItem(transferKey);
    } catch (_error) {
      // The ordinary #q link still quotes the post when storage is unavailable.
    }
  }

  function takeForNavigation() {
    try {
      var transfer = JSON.parse(window.sessionStorage.getItem(transferKey));
      window.sessionStorage.removeItem(transferKey);
      if (transfer?.href === window.location.href && transfer.expires >= Date.now() && typeof transfer.text === "string") return transfer.text;
    } catch (_error) {
      // An absent or invalid transfer does not affect an ordinary quote link.
    }
    return "";
  }

  function eventLink(event) {
    return event.target.closest?.(citeLink + ", a[data-highlight-reply]");
  }

  // A pointer press can collapse the browser selection before the click fires.
  document.addEventListener("pointerdown", function (event) {
    pressedQuote = null;
    var link = eventLink(event);
    var cite = link && quoteTarget(link);
    if (event.button === 0 && cite) pressedQuote = {link: link, text: selectedText(cite)};
  }, true);

  document.addEventListener("pointercancel", function () { pressedQuote = null; }, true);

  document.addEventListener("click", function (event) {
    var pressed = pressedQuote;
    pressedQuote = null;
    if (event.defaultPrevented || event.button !== 0 || event.ctrlKey || event.metaKey || event.shiftKey || event.altKey) return;

    var link = eventLink(event);
    var cite = link && quoteTarget(link);
    if (!cite) return;

    var text = (event.detail && pressed?.link === link && pressed.text) || selectedText(cite);
    if (link !== cite && !text) return;

    var postId = cite.dataset.citeReply;
    if (!/^\d+$/.test(postId)) return;

    var field = cite.dataset.citeMode !== "navigate" && replyField();
    if (field) {
      event.preventDefault();
      insertQuote(field, postId, text, false);
      return;
    }

    var destination = new URL(cite.href);
    if (destination.origin !== window.location.origin || destination.hash !== "#q" + postId) return;
    saveForNavigation(destination.href, text);
    if (link !== cite) {
      event.preventDefault();
      window.location.assign(destination.href);
    }
  });

  function quoteFromHash() {
    var match = /^#q(\d+)$/.exec(window.location.hash);
    var field = match && replyField();
    if (!field) return;

    var postId = match[1];
    insertQuote(field, postId, takeForNavigation(), true);
    window.history.replaceState(window.history.state, "", "#" + postId);

    var post = document.getElementById(postId) || document.getElementById("op_" + postId);
    if (post) {
      if (window.highlightReply) window.highlightReply(postId);
      window.requestAnimationFrame(function () { post.scrollIntoView({block: "start"}); });
    }
  }

  // Run after the existing form initialization has restored any draft.
  window.addEventListener("DOMContentLoaded", quoteFromHash);
  window.addEventListener("hashchange", quoteFromHash);

  window.citeReply = function (postId, fromLink) {
    var field = replyField();
    if (field && /^\d+$/.test(postId)) insertQuote(field, String(postId), "", Boolean(fromLink));
    return false;
  };
})(window, document);
