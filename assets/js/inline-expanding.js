/*
 * Derived from Tinyboard's inline-expanding.js.
 * Released under the MIT license.
 * Copyright (c) 2012-2013 Michael Save
 * Copyright (c) 2013-2014 Marcin Łabanowski
 */

(function (window, document, $) {
  "use strict";

  if (!$) return;

  var DEFAULT_MAX_IMAGES = 10;

  function configuredMaxImages() {
    var runtime = window.EirinchanRuntime || {};
    var configured = runtime.inlineExpandMax;

    return Number.isInteger(configured) && configured >= 0
      ? configured
      : DEFAULT_MAX_IMAGES;
  }

  function bindInlineExpand(root) {
    var $root = root ? $(root) : $(document);
    var $threads;

    if ($root.is('div[id^="thread_"]')) {
      $threads = $root;
    } else {
      $threads = $root.find('div[id^="thread_"]');

      if (!$threads.length) {
        $threads = $root.closest('div[id^="thread_"]');
      }
    }

    $threads.each(function () {
      inlineExpandThread.call(this);
    });
  }

  function thumbnailElement(link) {
    return link.querySelector("canvas.post-image, img.post-image");
  }

  function fullImageElement(link) {
    return link.querySelector("img.full-image");
  }

  function smoothEnlargeEnabled() {
    var checkbox = document.querySelector("#smoothImageEnlarge input");
    if (checkbox) return checkbox.checked;
    try {
      return window.localStorage.getItem("smoothImageEnlarge") !== "false";
    } catch (_error) {
      return true;
    }
  }

  function showImage(thumbnail, image) {
    var start = thumbnail.getBoundingClientRect();
    thumbnail.style.display = "none";
    image.style.display = "";

    if (!image.animate || !smoothEnlargeEnabled() || (window.matchMedia && window.matchMedia("(prefers-reduced-motion: reduce)").matches)) {
      return;
    }

    // Keep the final layout throughout. Animating width makes shrink-to-fit
    // replies apply the image's percentage max-width twice until the last frame.
    var end = image.getBoundingClientRect();
    if (start.width > 0 && end.width > start.width) {
      var scale = start.width / end.width;
      var x = start.left - end.left;
      var y = start.top - end.top;
      var animation = image.animate([
        {transformOrigin: "top left", transform: "translate(" + x + "px, " + y + "px) scale(" + scale + ")"},
        {transformOrigin: "top left", transform: "none"}
      ], {
        duration: 100,
        easing: "cubic-bezier(0.25, 1, 0.35, 1)"
      });
      $(image).data("inlineAnimation", animation);
    }
  }

  function restoreThumbnail(link, thumbnail) {
    if (link.parentNode.className.indexOf("multifile") > -1) {
      link.parentNode.style.width = $(link).data("width");
    }

    thumbnail.style.opacity = "";
    thumbnail.style.display = "";
    var image = fullImageElement(link);

    if (image) {
      var animation = $(image).data("inlineAnimation");
      if (animation) animation.cancel();
      $(image).removeData("inlineAnimation");
      image.style.display = "none";
      image.removeAttribute("src");
    }

    $(link).removeData("expanded");
    delete link.dataset.liveMediaActive;
    thumbnail.style.filter = "";
  }

  function loadingQueue() {
    var maxImages = configuredMaxImages();
    var loading = 0;
    var waiting = [];

    function update() {
      var element;

      while (loading < maxImages || maxImages === 0) {
        element = waiting.shift();
        if (!element) return;

        loading += 1;
        element.deferred.resolve();
      }
    }

    return {
      remove: function (element) {
        var index = waiting.indexOf(element);

        if (index > -1) {
          waiting.splice(index, 1);
        }

        if ($(element).data("imageLoading") === "true") {
          $(element).data("imageLoading", "false");
          $(fullImageElement(element)).off(".inlineExpand");
          loading -= 1;
          update();
        }
      },

      add: function (element) {
        element.deferred = $.Deferred();
        element.deferred.done(function () {
          var thumbnail = thumbnailElement(element);
          var image = fullImageElement(element);

          if (!thumbnail || !image) {
            loading -= 1;
            $(element).data("imageLoading", "false");
            update();
            return;
          }

          // Wait for pixels, not just dimensions, so slow downloads animate too.
          $(image).one("load.inlineExpand error.inlineExpand", function (event) {
            $(image).off(".inlineExpand");
            $(element).data("imageLoading", "false");
            loading -= 1;
            if (event.type === "load") {
              showImage(thumbnail, image);
            } else {
              restoreThumbnail(element, thumbnail);
            }
            update();
          });

          $(element).data("imageLoading", "true");
          image.setAttribute("src", image.dataset.fullImageSrc || element.href);
        });

        if (loading < maxImages || maxImages === 0) {
          loading += 1;
          element.deferred.resolve();
        } else {
          waiting.push(element);
        }
      }
    };
  }

  function inlineExpandThread() {
    var links = this.querySelectorAll('a[data-inline-expandable="true"]');
    var queue = loadingQueue();

    for (var index = 0; index < links.length; index += 1) {
      var link = links[index];
      if (typeof link !== "object" || link.dataset.inlineExpandBound) continue;

      link.dataset.inlineExpandBound = "true";
      link.onclick = function (event) {
        var image;
        var postBody;
        var stillOpen;
        var canvas;
        var shouldScroll;
        var thumbnail = thumbnailElement(this);
        var padding = 5;
        var boardlist = $(".boardlist")[0];

        if (!thumbnail) return true;
        if (thumbnail.className === "hidden") return false;
        if (event.which === 2 || event.ctrlKey) return true;

        if (!$(this).data("expanded")) {
          if (this.parentNode.className.indexOf("multifile") > -1) {
            $(this).data("width", this.parentNode.style.width);
          }

          this.parentNode.removeAttribute("style");
          $(this).data("expanded", "true");
          this.dataset.liveMediaActive = "true";

          if (thumbnail.tagName === "CANVAS") {
            canvas = thumbnail;
            thumbnail = thumbnail.nextElementSibling;
            this.removeChild(canvas);
            canvas.style.display = "block";
          }

          thumbnail.style.opacity = "0.4";
          thumbnail.style.filter = "alpha(opacity=40)";

          image = fullImageElement(this);
          if (!image) {
            image = document.createElement("img");
            image.className = "full-image";
            image.style.display = "none";
            image.setAttribute("alt", "Fullsized image");
            image.dataset.fullImageSrc = this.href;
            this.appendChild(image);
          }

          queue.add(this);
        } else {
          queue.remove(this);
          shouldScroll = event.target.className === "full-image";

          restoreThumbnail(this, thumbnail);

          if (shouldScroll) {
            postBody = $(thumbnail).closest(".post");

            if (!postBody.length) {
              if (
                localStorage.no_animated_gif === "true" &&
                typeof window.unanimate_gif === "function"
              ) {
                window.unanimate_gif(thumbnail);
              }

              return false;
            }

            stillOpen = postBody
              .find(".post-image")
              .filter(function () {
                return $(this).parent().data("expanded") === "true";
              }).length;

            if (boardlist && $(boardlist).css("position") === "fixed") {
              padding += boardlist.getBoundingClientRect().height;
            }

            if (stillOpen > 0) {
              if (thumbnail.getBoundingClientRect().top - padding < 0) {
                $(document).scrollTop($(thumbnail).parent().parent().offset().top - padding);
              }
            } else if (postBody[0].getBoundingClientRect().top - padding < 0) {
              $(document).scrollTop(postBody.offset().top - padding);
            }
          }

          if (
            localStorage.no_animated_gif === "true" &&
            typeof window.unanimate_gif === "function"
          ) {
            window.unanimate_gif(thumbnail);
          }
        }

        return false;
      };
    }
  }

  $(document).ready(function () {
    window.bind_inline_expanding = bindInlineExpand;
    bindInlineExpand(document.body);

    $(document).on("fragment_init", function (_event, root) {
      bindInlineExpand(root);
    });

    $(document).on("new_post", function (_event, post) {
      bindInlineExpand(post);
    });
  });
})(window, document, window.jQuery);
