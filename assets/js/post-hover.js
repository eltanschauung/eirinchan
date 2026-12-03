(function (window, document) {
  "use strict";

  var $ = window.jQuery;
  if (!$) return;

  var ready = window.onReady || function (callback) {
    $(callback);
  };

  ready(function () {
    var linkSelector =
      'div.body a:not([rel="nofollow"]), p.intro span.mentioned a';
    var cachedPreviews = new Map();
    var pendingPreviews = new Map();
    var cacheLimit = 64;
    var cacheLifetimeMs = 30000;

    function boardValue(element) {
      var owner = $(element).closest("[data-board]").first();
      return owner.length ? String(owner.attr("data-board") || "") : "";
    }

    function findPost(board, postId) {
      return $(
        'div.post[id="reply_' + postId + '"], div.post[id="op_' + postId + '"]'
      ).filter(function () {
        return boardValue(this) === board;
      }).first();
    }

    function openingFiles(post) {
      if (!post.hasClass("op")) return $();

      return post.closest("div.thread").first().children(".files").first();
    }

    function readPreview(response, target) {
      var template = document.createElement("template");
      template.innerHTML = response;
      var post = template.content.firstElementChild;

      if (
        template.content.childElementCount === 1 &&
        post.dataset.quotePreview === target.postId &&
        post.dataset.board === target.board
      ) {
        return post;
      }

      return null;
    }

    function requestPreview(target) {
      var url = "/" + encodeURIComponent(target.board) + "/res/preview/" + target.postId;
      var cached = cachedPreviews.get(url);

      if (cached) {
        cachedPreviews.delete(url);
        if (cached.expiresAt > Date.now()) {
          cachedPreviews.set(url, cached);
          return Promise.resolve(cached.post);
        }
      }

      if (pendingPreviews.has(url)) return pendingPreviews.get(url);

      var request = new Promise(function (resolve) {
        $.ajax({
          url: url,
          dataType: "html",
          timeout: 10000,
          success: function (response) {
            resolve(readPreview(response, target));
          },
          error: function () {
            resolve(null);
          }
        });
      }).then(function (post) {
        pendingPreviews.delete(url);
        if (post) {
          cachedPreviews.set(url, {post: post, expiresAt: Date.now() + cacheLifetimeMs});
          if (cachedPreviews.size > cacheLimit) {
            cachedPreviews.delete(cachedPreviews.keys().next().value);
          }
        }
        return post;
      });

      pendingPreviews.set(url, request);
      return request;
    }

    function targetForLink(link) {
      var href = link.attr("href") || "";
      var url;
      try {
        url = new URL(href, window.location.href);
      } catch (_error) {
        return null;
      }
      if (url.origin !== window.location.origin) return null;

      var hrefMatch = url.pathname.match(/^\/([^/]+)\/res\//);
      var textMatch;
      var postId;

      if (link.is("[data-thread]")) {
        postId = link.attr("data-thread");
      } else if (link.is("[data-highlight-reply]")) {
        postId = link.attr("data-highlight-reply");
      } else {
        textMatch = link.text().trim().match(/^>>(?:>\/([^/]+)\/)?(\d+)$/);
        if (!textMatch) return null;
        postId = textMatch[2];
      }

      if (!/^\d+$/.test(String(postId || ""))) return null;

      var sourceBoard = boardValue(link);
      if (!sourceBoard) return null;

      var board = sourceBoard;
      if (link.is("[data-thread]")) {
        board = $('form[name="post"] input[name="board"]').val() || sourceBoard;
      } else if (textMatch && textMatch[1]) {
        board = textMatch[1];
      } else if (hrefMatch && hrefMatch[1]) {
        board = hrefMatch[1];
      }

      return {
        board: String(board),
        postId: String(postId),
        threadLink: link.is("[data-thread]")
      };
    }

    function previewPost(post, target) {
      var preview = post.clone();

      preview.find(">.reply, >br").remove();
      preview.find("span.mentioned").remove();
      preview.find("a.post_anchor").remove();

      var files = openingFiles(post);
      if (files.length && !preview.children(".files").length) {
        preview.prepend(files.clone(true, true));
      }

      return preview
        .attr("id", "post-hover-" + target.postId)
        .attr("data-board", target.board)
        .addClass("post-hover reply post")
        .css({
          "border-style": "solid",
          "box-shadow": "1px 1px 1px #999",
          display: "block",
          position: "absolute",
          "font-style": "normal",
          "z-index": "100"
        });
    }

    function postIsFullyVisible(post) {
      if (!post.is(":visible")) return false;

      var top = post.offset().top;
      var viewportTop = $(window).scrollTop();
      var viewportBottom = viewportTop + $(window).height();
      return top >= viewportTop && top + post.height() <= viewportBottom;
    }

    function installHover(linkElement) {
      var link = $(linkElement);
      var target = targetForLink(link);
      if (!target) return;

      var post = $();
      var hoverSequence = 0;
      var lastPointer = {x: 0, y: 0};

      function show() {
        if (!post.length) return;

        if (postIsFullyVisible(post)) {
          post.addClass("highlighted");
          return;
        }

        $(".post-hover").remove();
        $("body").first().append(previewPost(post, target));
        link.trigger("mousemove");
      }

      link
        .hover(
          function (event) {
            var sequence = ++hoverSequence;
            lastPointer = {x: event.pageX, y: event.pageY};
            post = findPost(target.board, target.postId);

            if (post.length) {
              show();
              return;
            }

            requestPreview(target).then(function (preview) {
              if (hoverSequence !== sequence || !linkElement.isConnected) return;

              post = findPost(target.board, target.postId);
              if (!post.length && preview) post = $(preview);
              show();
            });
          },
          function () {
            ++hoverSequence;
            if (post && post.length && !post.hasClass("poster-id-highlighted")) {
              post.removeClass("highlighted");
            }
            $(".post-hover").remove();
          }
        )
        .mousemove(function (event) {
          var preview = $(
            '#post-hover-' +
              target.postId +
              '[data-board="' +
              target.board +
              '"]'
          );
          if (!preview.length) return;

          var viewportTop = $(window).scrollTop();
          if (target.threadLink) viewportTop = 0;

          var pointerY = event.pageY;
          if (target.threadLink) pointerY -= $(window).scrollTop();

          var top = (pointerY || lastPointer.y) - 10;
          if (pointerY < viewportTop + 15) {
            top = viewportTop;
          } else if (
            pointerY >
            viewportTop + $(window).height() - preview.height() - 15
          ) {
            top = viewportTop + $(window).height() - preview.height() - 15;
          }

          preview.css("left", event.pageX ? event.pageX : lastPointer.x).css("top", top);
        });
    }

    function initHover(root) {
      var scope = root ? $(root) : $(document);

      scope
        .filter(linkSelector)
        .add(scope.find(linkSelector))
        .each(function () {
          if (this.dataset.postHoverBound === "true") return;
          this.dataset.postHoverBound = "true";
          installHover(this);
        });
    }

    initHover(document.body);
    window.init_hover = initHover;

    $(document).on("fragment_init", function (_event, root) {
      initHover(root);
    });
    $(document).on("new_post", function (_event, root) {
      initHover(root);
    });
  });
})(window, document);
