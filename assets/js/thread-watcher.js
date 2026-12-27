(function () {
  "use strict";

  if (window.EirinchanWatcher) return;

  const controls = "[data-thread-watch]";
  const threads = ".thread[data-thread-id]";
  const pending = new Set();
  const seenRequests = new Map();
  let writes = Promise.resolve();
  let revision = 0;
  let refresh = null;
  let tab = null;

  function translate(message) {
    return typeof window._ === "function" ? window._(message) : message;
  }

  function dispatch(name, detail) {
    document.dispatchEvent(new CustomEvent(name, {detail}));
    if (window.jQuery) window.jQuery(document).trigger(name, [detail]);
  }

  function csrfToken(trigger) {
    const form = trigger && trigger.closest("form");
    const field = form?.querySelector('input[name="_csrf_token"]') ||
      document.querySelector('meta[name="csrf-token"]') ||
      document.querySelector('input[name="_csrf_token"]');
    return field && (field.content || field.value);
  }

  function count(value) {
    const n = Number(value);
    return Number.isSafeInteger(n) && n >= 0 ? n : 0;
  }

  function metricsFrom(source = {}) {
    return {
      watcher_count: count(source.watcher_count),
      watcher_unread_count: count(source.watcher_unread_count),
      watcher_you_count: count(source.watcher_you_count)
    };
  }

  function metricsFromResponse(response) {
    return metricsFrom({
      watcher_count: response.headers.get("x-watcher-count"),
      watcher_unread_count: response.headers.get("x-watcher-unread-count"),
      watcher_you_count: response.headers.get("x-watcher-you-count")
    });
  }

  function currentMetrics() {
    const dataset = document.body?.dataset || {};

    return metricsFrom({
      watcher_count: dataset.watcherCount || window.watcher_count,
      watcher_unread_count: dataset.watcherUnreadCount || window.watcher_unread_count,
      watcher_you_count: dataset.watcherYouCount || window.watcher_you_count
    });
  }

  function updateMetrics(source) {
    const metrics = metricsFrom(source);
    const body = document.body;
    const link = document.getElementById("watcher-link");

    window.watcher_count = metrics.watcher_count;
    window.watcher_unread_count = metrics.watcher_unread_count;
    window.watcher_you_count = metrics.watcher_you_count;

    if (body && body.dataset) {
      body.dataset.watcherCount = String(metrics.watcher_count);
      body.dataset.watcherUnreadCount = String(metrics.watcher_unread_count);
      body.dataset.watcherYouCount = String(metrics.watcher_you_count);
    }

    if (link) {
      const label =
        translate("Watcher") +
        (metrics.watcher_count > 0 ? " (" + metrics.watcher_count + ")" : "");

      link.title = label;
      link.setAttribute("aria-label", label);
      link.dataset.count = String(metrics.watcher_count);
      link.dataset.unreadCount = String(metrics.watcher_unread_count);
      link.classList.toggle("has-unread", metrics.watcher_unread_count > 0);
      link.classList.toggle("replies-quoting-you", metrics.watcher_you_count > 0);
    }

    dispatch("watcher:metrics", metrics);
    return metrics;
  }

  function identity(node) {
    return {
      board: node.closest("[data-board]")?.dataset.board || window.board_name || "",
      id: node.closest("[data-thread-id]")?.dataset.threadId || ""
    };
  }

  function matches(node, board, id) {
    const target = identity(node);
    return target.board === board && target.id === String(id);
  }

  function setWatched(node, watched) {
    node.dataset.watched = String(watched);
    if (!node.matches(controls)) return;

    const label = watched ? translate("Unwatch") : translate("Watch");
    if (node.classList.contains("watch-thread-link")) {
      node.classList.toggle("watched", watched);
      node.title = label + " Thread";
      node.setAttribute("aria-label", node.title);
    } else {
      node.textContent = "[" + label + "]";
    }
  }

  function syncThread(board, id, watched) {
    document.querySelectorAll(controls + ", " + threads).forEach(node => {
      if (matches(node, board, id)) setWatched(node, watched);
    });
    dispatch("watcher:changed", {board, thread_id: count(id), watched: !!watched});
  }

  function busy(node, value) {
    if (value) {
      node.dataset.pending = "true";
      node.setAttribute("aria-busy", "true");
    } else {
      delete node.dataset.pending;
      node.removeAttribute("aria-busy");
    }
  }

  function watcherUrl(board, id) {
    if (!board || board === "." || board === ".." || !/^\d+$/.test(id) || !count(id)) return null;
    return "/watcher/" + encodeURIComponent(board) + "/" + count(id);
  }

  // Bound each request so a stalled response cannot block the queue indefinitely.
  function requestWatcher(url, options) {
    return fetch(url, {
      mode: "same-origin", credentials: "same-origin", redirect: "error",
      signal: window.AbortSignal?.timeout?.(15000),
      ...options
    });
  }

  // Even unrelated writes return browser-wide totals. Publish them in order.
  function write(url, method, trigger, body, apply) {
    const token = csrfToken(trigger);
    if (!token) return Promise.reject(new Error("Missing CSRF token"));

    const request = writes.then(async () => {
      const response = await requestWatcher(url, {
        method,
        headers: {
          Accept: "application/json",
          "X-Requested-With": "XMLHttpRequest",
          "X-CSRF-Token": token,
          ...(body && {"Content-Type": "application/json"})
        },
        body: body && JSON.stringify(body)
      });

      if (!response.ok) {
        throw Object.assign(new Error("Watcher request failed"), {status: response.status});
      }

      const payload = JSON.parse(await response.text());
      if (payload?.ok !== true) throw new Error("Invalid watcher response");
      revision++;
      if (apply) apply(payload);
      updateMetrics(payload);
      refreshVisibleList();
      return payload;
    });

    writes = request.catch(() => {});
    return request;
  }

  function ensureWatcherTab() {
    const options = window.Options;
    if (!options?.get_tab || !options.add_tab) return null;
    if (tab) return tab;
    tab = options.get_tab("watcher") || options.add_tab("watcher", "eye", translate("Watcher"));
    if (!document.getElementById("watcher-tab-content")) {
      const content = document.createElement("div");
      content.id = "watcher-tab-content";
      content.textContent = translate("Loading...");
      tab.content.append(content);
    }

    const webm = options.get_tab("webm");
    if (webm?.icon && tab.icon?.insertAfter) tab.icon.insertAfter(webm.icon);

    const select = options.select_tab;
    if (select) {
      options.select_tab = function (name) {
        const result = select.apply(this, arguments);
        if (name === "watcher") refreshWatcherTab().catch(() => {});
        return result;
      };
    }
    return tab;
  }

  function openWatcher() {
    if (!ensureWatcherTab() || !window.Options.show || !window.Options.select_tab) {
      window.location.assign("/watcher");
      return;
    }
    window.Options.show();
    window.Options.select_tab("watcher");
  }

  function pageList() {
    return document.querySelector(".watcher-page-shell .watcher-page");
  }

  function refreshVisibleList() {
    const icon = tab?.icon?.[0] || tab?.icon;
    if (pageList() || icon?.classList?.contains("active")) {
      refreshWatcherTab({silent: true}).catch(() => {});
    }
  }

  // Share a read across the page and Options. A mutation during the fetch
  // supersedes it, so the old response must never replace the newer list.
  function refreshWatcherTab({silent = false} = {}) {
    ensureWatcherTab();
    const content = document.getElementById("watcher-tab-content");
    if (!content && !pageList()) return Promise.resolve(null);
    if (refresh && refresh.revision === revision) return refresh.request;

    const current = {revision};
    refresh = current;
    current.request = loadList(current, content, silent);
    return current.request;
  }

  async function loadList(current, content, silent) {
    try {
      const response = await requestWatcher("/watcher/fragment", {
        cache: "no-store",
        headers: {Accept: "text/html", "X-Requested-With": "XMLHttpRequest"}
      });
      if (!response.ok) throw new Error("Watcher refresh failed");
      const html = await response.text();
      if (current.revision !== revision) return null;
      const list = new DOMParser().parseFromString(html, "text/html").body.firstElementChild;
      if (!list?.matches(".watcher-page")) throw new Error("Invalid watcher fragment");

      const page = pageList();
      if (page) page.replaceWith(list.cloneNode(true));
      if (content) content.replaceChildren(list);
      updateMetrics(metricsFromResponse(response));
      for (const root of [content, page && pageList()]) {
        if (root) window.EirinchanFrontend?.initFragment?.(root, {reason: "watcher-refresh"});
      }
      return html;
    } catch (error) {
      if (!silent && current.revision === revision && content && !content.querySelector(".watcher-page")) {
        content.textContent = translate("Watcher refresh failed.");
      }
      throw error;
    } finally {
      if (refresh === current) refresh = null;
    }
  }

  async function toggleWatch(control) {
    const {board, id} = identity(control);
    const url = watcherUrl(board, id);
    if (!url || pending.has(url) || pending.has("/watcher")) return;
    const method = control.dataset.watched === "true" ? "DELETE" : "POST";
    const setBusy = value => document.querySelectorAll(controls).forEach(node => {
      if (matches(node, board, id)) busy(node, value);
    });
    pending.add(url);
    setBusy(true);
    try {
      return await write(url, method, control, null, payload => {
        syncThread(board, id, payload.watched);
      });
    } catch (error) {
      if (error.status === 404) {
        syncThread(board, id, false);
        revision++;
        refreshVisibleList();
        return null;
      }
      window.alert(translate(error.status === 429 ? "Watcher thread limit reached." : "Watcher update failed."));
    } finally {
      pending.delete(url);
      setBusy(false);
    }
  }

  async function clearAllWatches(trigger) {
    if (pending.has("/watcher")) return null;
    pending.add("/watcher");
    if (trigger) busy(trigger, true);
    try {
      const payload = await write("/watcher", "DELETE", trigger, null, () => {
        document.querySelectorAll(controls + ", " + threads).forEach(node => setWatched(node, false));
      });
      dispatch("watcher:cleared", payload);
      return payload;
    } catch (error) {
      window.alert(translate("Watcher update failed."));
      throw error;
    } finally {
      pending.delete("/watcher");
      if (trigger) busy(trigger, false);
    }
  }

  function markSeen(board, id, lastSeen) {
    const url = watcherUrl(board, id);
    if (!url || !count(lastSeen)) return Promise.resolve(null);
    const key = url + ":" + lastSeen;
    if (!seenRequests.has(key)) {
      const request = write(url, "PATCH", document.body, {last_seen_post_id: lastSeen})
        .catch(() => null)
        .finally(() => seenRequests.delete(key));
      seenRequests.set(key, request);
    }
    return seenRequests.get(key);
  }

  function syncCurrentThreadSeen() {
    const thread = document.getElementById("thread-refresh-target")?.closest(threads);
    if (thread?.dataset.watched !== "true") return Promise.resolve(null);
    const {board, id} = identity(thread);
    let latest = count(id);
    for (const post of thread.querySelectorAll(".post[id]")) {
      const match = /(\d+)$/.exec(post.id);
      if (match) latest = Math.max(latest, count(match[1]));
    }
    return markSeen(board, id, latest);
  }

  function attachMenuIntegration(menu) {
    if (!menu || menu.__watchThreadMenuInstalled) return;
    menu.__watchThreadMenuInstalled = true;
    menu.add_item("watch_thread_menu", translate("Watch"));
    menu.onclick((event, buffer) => {
      const thread = event.target.closest(".post")?.closest(threads);
      const item = buffer.find("#watch_thread_menu").off("click.eirinchanWatcher");
      if (!thread) return item.addClass("hidden");
      const {board, id} = identity(thread);
      const watched = (thread.querySelector(controls) || thread).dataset.watched === "true";
      item.removeClass("hidden").text(watched ? translate("Unwatch") : translate("Watch"))
        .on("click.eirinchanWatcher", click => {
          click.preventDefault();
          const live = Array.from(document.querySelectorAll(controls)).find(node => matches(node, board, id));
          if (live) toggleWatch(live);
        });
    });
  }

  function handleClick(event) {
    const node = event.target.closest?.("#watcher-link, #watcher-unwatch-all, " + controls);
    if (!node) return;
    if (node.id === "watcher-link" &&
        (event.button || event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)) return;
    event.preventDefault();
    if (node.id === "watcher-link") openWatcher();
    else if (node.id === "watcher-unwatch-all") clearAllWatches(node).catch(() => {});
    else toggleWatch(node);
  }

  function observeIndexMentions() {
    const board = document.getElementById("board-threads");
    if (!board || !window.IntersectionObserver) return;

    const selector = '[data-quote-annotation="you"]';
    const visible = new Set();
    const acknowledged = new Map();
    let timer;
    let requesting = false;

    function schedule() {
      window.clearTimeout(timer);
      if (!requesting && visible.size && !document.hidden) {
        timer = window.setTimeout(flush, 350);
      }
    }

    function visibleBatch() {
      const batch = new Map();
      // Bound the history even on long-lived auto-reloading indexes. Keep
      // currently visible acknowledgements so large viewports cannot loop.
      const limit = 500 + visible.size;
      let boardUri;
      for (const marker of visible) {
        if (!marker.isConnected || !marker.closest("#board-threads .body")) continue;
        const thread = marker.closest('.thread[data-watched="true"][data-board][data-thread-id]');
        const match = /^reply_(\d+)$/.exec(marker.closest(".post[id]")?.id);
        if (!thread || !match) continue;
        const {board, id} = identity(thread);
        const key = board + ":" + match[1];
        if (acknowledged.has(key) || (boardUri && boardUri !== board)) continue;
        if (window.getComputedStyle(marker).visibility !== "visible") continue;
        boardUri = board;
        batch.set(key, {id: match[1], thread: id});
        if (batch.size === 100) break;
      }
      if (acknowledged.size > limit) {
        const active = new Set();
        for (const marker of visible) {
          const post = marker.closest(".post[id]");
          if (post) active.add(identity(post).board + ":" + post.id.slice(6));
        }
        for (const key of acknowledged.keys()) {
          if (!active.has(key)) acknowledged.delete(key);
          if (acknowledged.size <= limit) break;
        }
      }
      return {boardUri, batch};
    }

    async function flush() {
      if (document.hidden || requesting) return;
      const {boardUri, batch} = visibleBatch();
      if (!batch.size) return;
      requesting = true;
      try {
        await write("/watcher/" + encodeURIComponent(boardUri) + "/mentions/seen", "POST", document.body,
          {post_ids: Array.from(batch.values(), mention => mention.id)}, () => {
            batch.forEach((mention, key) => acknowledged.set(key, boardUri + ":" + mention.thread));
          });
      } catch (_) {
        // Retry on a new visibility event, never in a tight loop on failure.
        return;
      } finally {
        requesting = false;
      }
      schedule();
    }

    const observer = new IntersectionObserver(entries => {
      for (const entry of entries) {
        if (entry.isIntersecting && entry.intersectionRatio >= 0.5) visible.add(entry.target);
        else visible.delete(entry.target);
      }
      schedule();
    }, {threshold: 0.5});

    function visit(root, callback) {
      if (root.nodeType !== 1) return;
      if (root.matches(selector)) callback(root);
      root.querySelectorAll(selector).forEach(callback);
    }

    function observe(marker) {
      if (marker.closest("#board-threads .body")) observer.observe(marker);
    }

    visit(board, observe);
    // Auto-reload replaces the entire board target. Follow its stable parent.
    const target = board.closest("#board-refresh-target") || board;
    new MutationObserver(records => {
      for (const record of records) {
        record.removedNodes.forEach(node => visit(node, marker => {
          if (marker.isConnected && marker.closest("#board-threads .body")) return;
          visible.delete(marker);
          observer.unobserve(marker);
        }));
        record.addedNodes.forEach(node => visit(node, observe));
      }
    }).observe(target.parentNode, {childList: true, subtree: true});

    document.addEventListener("visibilitychange", schedule);
    document.addEventListener("watcher:cleared", () => acknowledged.clear());
    document.addEventListener("watcher:changed", event => {
      const watch = event.detail;
      if (!watch.watched) {
        const thread = watch.board + ":" + watch.thread_id;
        acknowledged.forEach((value, key) => {
          if (value === thread) acknowledged.delete(key);
        });
      }
      schedule();
    });
  }

  function initialize() {
    updateMetrics(currentMetrics());
    ensureWatcherTab();
    if (window.jQuery) {
      window.jQuery(document).on("menu_ready.eirinchanWatcher", () => attachMenuIntegration(window.Menu));
      attachMenuIntegration(window.Menu);
    }
    document.addEventListener("click", handleClick);
    observeIndexMentions();
  }

  window.markWatchedThreadSeen = markSeen;
  window.sync_thread_seen = syncCurrentThreadSeen;
  window.EirinchanWatcher = {
    clear: clearAllWatches,
    markSeen: markSeen,
    metrics: currentMetrics,
    open: openWatcher,
    refresh: refreshWatcherTab,
    syncThread: syncThread,
    updateMetrics: updateMetrics
  };

  if (document.readyState === "loading") {
    document.addEventListener("DOMContentLoaded", initialize, { once: true });
  } else {
    initialize();
  }
})();
