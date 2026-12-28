(function (window, document) {
  "use strict";

  var activeMedia = "[data-live-media-active], img.full-image[src], iframe, embed[src], " +
    "object[data], ruffle-player, ruffle-object, ruffle-embed";

  function hasActiveMedia(root) {
    if (!root) return false;

    // Explicit markers also cover files still queued for loading. Embedded
    // documents can keep running even when they have no layout box.
    if (root.matches?.(activeMedia) || root.querySelector(activeMedia)) {
      return true;
    }

    return Array.prototype.some.call(root.querySelectorAll("audio, video"), function (media) {
      return (!media.paused && !media.ended) || media.getClientRects().length > 0;
    });
  }

  function replies(container) {
    return Array.from(container.children).filter(function (node) {
      return node.matches("div.post.reply[id]");
    });
  }

  function separatorAfter(reply) {
    var next = reply.nextElementSibling;
    return next && next.tagName === "BR" ? next : null;
  }

  function sameReplyVersion(current, incoming) {
    var version = incoming.dataset.fragmentVersion;
    return !!(current && version && current.dataset.fragmentVersion === version);
  }

  function reconcileReplies(container, ordered) {
    var current = replies(container);
    var retained = new Set(ordered);
    var breaks = new Map();
    var last = current[current.length - 1];
    var tail = container.lastElementChild;
    var anchor = last ? (separatorAfter(last) || last).nextElementSibling :
      tail && tail.matches("br.clear") ? tail : null;

    current.forEach(function (reply) {
      var separator = separatorAfter(reply);
      if (retained.has(reply)) {
        breaks.set(reply, separator);
      } else {
        reply.remove();
        if (separator) separator.remove();
      }
    });

    // Build the requested order around existing nodes, leaving correctly
    // positioned replies connected so browsing contexts and controls survive.
    for (var index = ordered.length - 1; index >= 0; index -= 1) {
      var reply = ordered[index];
      var separator = breaks.get(reply) || document.createElement("br");
      separator.className = "clear";
      if (separator.parentNode !== container || separator.nextElementSibling !== anchor) {
        container.insertBefore(separator, anchor);
      }
      if (reply.parentNode !== container || reply.nextElementSibling !== separator) {
        container.insertBefore(reply, separator);
      }
      anchor = reply;
    }
  }

  var announced = new WeakSet();

  function announce(post) {
    if (!post || announced.has(post)) return;
    announced.add(post);
    if (typeof window.EirinchanFrontend?.dispatchNewPost === "function") {
      window.EirinchanFrontend.dispatchNewPost(post);
    } else {
      window.jQuery(document).trigger("new_post", [post]);
    }
  }

  function refreshReply(post, isNew) {
    if (typeof window.syncBacklinksFromPost === "function") window.syncBacklinksFromPost(post);
    if (isNew) announce(post);
  }

  window.EirinchanLiveContent = {
    announce: announce,
    refreshReply: refreshReply,
    hasActiveMedia: hasActiveMedia,
    replies: replies,
    sameReplyVersion: sameReplyVersion,
    reconcileReplies: reconcileReplies
  };
})(window, document);
