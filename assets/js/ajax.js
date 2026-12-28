$(window).ready(function () {
  var csrfRefreshRequest = null;

  function currentCsrfToken() {
    var metaToken = document.querySelector('meta[name="csrf-token"]');
    if (metaToken && metaToken.content) {
      return metaToken.content;
    }

    var inputToken = document.querySelector('input[name="_csrf_token"]');
    return inputToken ? inputToken.value : "";
  }

  function applyCsrfToken(token) {
    if (!token) {
      return;
    }

    var metaToken = document.querySelector('meta[name="csrf-token"]');
    if (metaToken) {
      metaToken.setAttribute("content", token);
    }

    $('input[name="_csrf_token"]').val(token);
  }

  function refreshCsrfToken() {
    if (csrfRefreshRequest) {
      return csrfRefreshRequest;
    }

    csrfRefreshRequest = $.ajax({
      url: "/csrf-token",
      type: "GET",
      dataType: "json",
      cache: false,
      headers: {
        "Cache-Control": "no-cache",
        "X-Requested-With": "XMLHttpRequest"
      }
    })
      .then(function (payload) {
        var token = payload && payload.csrf_token;

        if (!token) {
          return $.Deferred().reject().promise();
        }

        applyCsrfToken(token);
        return token;
      })
      .always(function () {
        csrfRefreshRequest = null;
      });

    return csrfRefreshRequest;
  }

  function ajaxPostUrl(form) {
    return form.getAttribute("data-ajax-action") || "/api/post";
  }

  function alertText(result) {
    var messages = {
      ipaccess: "Authentication is required before this post can be submitted.",
      body_required: "This post requires a non-empty comment.",
      duplicate_post: "A post with the same content was already submitted recently.",
      duplicate_file: "This attachment is a duplicate of an existing file.",
      invalid_image: "The image could not be decoded or has an unsupported format.",
      mime_exploit: "The attachment failed the file content safety check.",
      invalid_file_type: "This board does not accept the attachment type or its contents do not match its extension.",
      invalid_user_flag: "One or more flag codes are invalid for this board.",
      upload_failed: "The server could not process or store the attachment. The post was not created.",
      media_busy: "The server is currently processing too many attachments.",
      sample_filename: "An attachment filename contains sample or p0_master. This board requires the original file."
    };
    return Object.prototype.hasOwnProperty.call(messages, result.error_code)
      ? _(messages[result.error_code]) : result.error;
  }

  function validationError(form, payload, files, reply) {
    var rules = JSON.parse(form.getAttribute("data-post-rules") || "null");
    if (!rules) return null;
    var body = payload.get("body") || "";
    var embed = (payload.get("embed") || "").trim();
    if (!(body.trim()) && ((reply ? rules.force_body : rules.force_body_op) || (!files.length && !embed))) {
      return alertText({error_code: "body_required"});
    }
    if (!reply && rules.force_image_op && !files.length && !embed &&
        !(rules.allow_sticker_op && /^\s*:/m.test(body))) {
      return _("A new thread on this board requires an attachment.");
    }
    if (rules.max_body > 0 && body.length > rules.max_body && window.Intl && Intl.Segmenter &&
        Array.from(new Intl.Segmenter().segment(body)).length > rules.max_body) {
      return _("The comment exceeds the character limit of ") + rules.max_body + ".";
    }
    if (rules.maximum_lines > 0 && body.split("\n").length > rules.maximum_lines) {
      return _("The comment exceeds the line limit of ") + rules.maximum_lines + ".";
    }
    var flag = (payload.get("user_flag") || "").trim().toLowerCase();
    var meta = document.querySelector('meta[name="eirinchan:user-flag-allowed-values"]');
    if (rules.user_flag && flag && meta) {
      var allowed = JSON.parse(meta.content);
      var flags = rules.multiple_flags ? flag.split(",") : [flag];
      if ((rules.multiple_flags && Array.from(flag).length > 300) ||
          flags.some(function (code) { return code.trim() && !allowed.includes(code.trim()); })) {
        return alertText({error_code: "invalid_user_flag"});
      }
    }
    var extensions = (!reply && rules.allowed_ext_files_op) || rules.allowed_ext_files;
    var total = 0;
    for (var file of files) {
      var name = file.name.trim().toLowerCase();
      if (rules.reject_sample_filenames && /sample|p0_master/.test(name)) {
        return alertText({error_code: "sample_filename"});
      }
      if (extensions && !extensions.some(function (ext) {
        return name.endsWith(ext.toLowerCase()) && name.length > ext.length;
      })) {
        return _("File type not allowed. Accepted extensions are ") + extensions.join(", ") + ".";
      }
      total += file.size;
      var split = rules.multiimage_method === "split";
      if (rules.max_filesize > 0 && (split ? total : file.size) > rules.max_filesize) {
        return (split ? _("Combined file size exceeds ") : _("An attachment exceeds ")) +
          rules.max_filesize + _(" bytes.");
      }
    }
    return null;
  }

  function parsedErrorMessage(xhr) {
    if (!xhr) return null;
    var result = xhr.responseJSON;
    if (!result && xhr.responseText) {
      try {
        result = JSON.parse(xhr.responseText);
      } catch (_error) {
        return null;
      }
    }
    if (result && result.error) return alertText(result);
    var detail = result && result.errors && result.errors.detail;
    return typeof detail === "string" && detail.length ? detail : null;
  }

  function isCsrfFailure(xhr, parsedMessage) {
    if (!xhr || xhr.status !== 403) {
      return false;
    }

    if (xhr.responseJSON && xhr.responseJSON.csrf === true) {
      return true;
    }

    var message = (parsedMessage || "").toLowerCase();
    if (
      message.indexOf("csrf") !== -1 ||
      message.indexOf("forgery") !== -1 ||
      message.indexOf("out of date") !== -1
    ) {
      return true;
    }

    var responseText = (xhr.responseText || "").trim().toLowerCase();
    if (
      responseText.indexOf("csrf") !== -1 ||
      responseText.indexOf("forgery") !== -1 ||
      responseText === "forbidden"
    ) {
      return true;
    }

    return false;
  }

  $('input[type="submit"]').removeAttr("disabled");

  $(document).off("submit.ajax_post", "form[data-post-form]");
  $(document).on("submit.ajax_post", "form[data-post-form]", function () {
    if ($(this).data("ajax-native-submit")) {
      return true;
    }

    var form = this;
    var $form = $(form);
    var $submitInputs = $form.find('input[type="submit"]');
    var submitLabel = $submitInputs.val();
    var isReply = $form.find('input[name="thread_id"], input[name="thread"]').length > 0;

    if (window.FormData === undefined) {
      return true;
    }

    if ($form.data("ajax-posting")) {
      return false;
    }

    function resetFormState() {
      $form.removeData("ajax-posting");
      $submitInputs.val(submitLabel);
      $submitInputs.removeAttr("disabled");
    }

    function fallbackToBrowserSubmit() {
      $form.data("ajax-native-submit", true);

      $(form)
        .find('input[type="submit"]')
        .each(function () {
          var hidden = $("<input type=\"hidden\">");
          hidden.attr("name", $(this).attr("name"));
          hidden.val(submitLabel);
          $(this).after(hidden).replaceWith($("<input type=\"button\">").val(submitLabel));
        });

      try {
        $form.submit();
      } finally {
        $form.removeData("ajax-native-submit");
      }
    }

    function dispatchAfterPost(postPayload) {
      try {
        if (
          window.EirinchanFrontend &&
          typeof window.EirinchanFrontend.dispatchAjaxAfterPostSuccess === "function"
        ) {
          window.EirinchanFrontend.dispatchAjaxAfterPostSuccess(postPayload, form);
        } else {
          $(document).trigger("ajax_after_post", [postPayload, form]);
        }
      } catch (error) {
        console.error(error);
      }
    }

    function maybeMarkWatchedThreadSeen(postPayload) {
      if (!isReply || typeof window.markWatchedThreadSeen !== "function") {
        return;
      }

      var threadId = parseInt(
        $(form).find('input[name="thread_id"], input[name="thread"]').first().val(),
        10
      );
      var board = $(form).find('input[name="board"]').first().val();
      var threadElement = document.querySelector('.thread[data-thread-id="' + threadId + '"]');

      if (threadId && board && threadElement && threadElement.dataset.watched === "true") {
        window.markWatchedThreadSeen(board, threadId, postPayload.id);
      }
    }

    function updateThreadPageState(postPayload) {
      if (!isReply || !postPayload) {
        return;
      }

      if (postPayload.board_page_num) {
        $("#thread_stats_page").text(postPayload.board_page_num);
        $("#thread-refresh-target").attr("data-board-page-num", postPayload.board_page_num);
      }

      if (postPayload.board_page_path) {
        $("#thread-return, #thread-return-top").attr("href", postPayload.board_page_path);
        $("#thread-refresh-target").attr("data-board-page-path", postPayload.board_page_path);
      }
    }

    function clearPostFields(payload, files) {
      // A user may start editing the next draft while this request is in flight.
      var selected = $form.data("file-selector-files");
      $(form)
        .find(
          'input[name="subject"], input[name="file_url"], input[name="embed"], textarea[name="body"], input[type="file"]'
        )
        .filter(function () {
          if (this.type !== "file") return this.value === (payload.get(this.name) || "");
          var current = Array.isArray(selected) ? selected : Array.from(this.files || []);
          return current.every(function (file) { return files.indexOf(file) !== -1; });
        })
        .val("")
        .change();
    }

    function updateProgress(event) {
      if (!event.total) return;
      var progress =
        event.position === undefined
          ? Math.round((event.loaded * 100) / event.total)
          : Math.round((event.position * 100) / event.total);

      $(form)
        .find('input[type="submit"]')
        .val(_("Posting... (#%)").replace("#", progress));
    }

    function syncEnhancedUploadPayload(payload) {
      var selectedFiles = $form.data("file-selector-files");
      var inputName = $form.data("file-selector-input-name");

      if (
        $form.attr("data-file-selector-enhanced") !== "true" ||
        !inputName ||
        !Array.isArray(selectedFiles) ||
        typeof payload.delete !== "function"
      ) {
        return;
      }

      payload.delete(inputName);

      selectedFiles.forEach(function (file) {
        payload.append(inputName, file);
      });
    }

    function start() {
      if (
        window.EirinchanUserFlagPreference &&
        typeof window.EirinchanUserFlagPreference.finalize === "function"
      ) {
        window.EirinchanUserFlagPreference.finalize(form);
      }

      var payload = new FormData(form);
      syncEnhancedUploadPayload(payload);
      payload.set("post", submitLabel);

      var files = [];
      payload.forEach(function (value) {
        if (value instanceof File && value.name) files.push(value);
      });

      var feedback = /^\/feedback(?:\s|$)/.test(payload.get("body") || "");
      var problem = feedback
        ? (files.length ? _("Feedback does not accept attachments.") : null)
        : validationError(form, payload, files, isReply);
      if (problem) {
        resetFormState();
        alert(problem);
        return;
      }
      submit(payload, files, true);
    }

    // A token refresh retries this submission once. Never read a new draft
    // or a new set of attachments from the form while a request is pending.
    function submit(payload, files, firstAttempt) {
      var token = currentCsrfToken();
      payload.set("_csrf_token", token);
      if (!files.length) {
        sendPost(payload, files, firstAttempt);
        return;
      }

      // Only send the policy inputs. Keep the original FormData for the approved upload.
      $.ajax({
        url: "/api/post/check",
        type: "POST",
        dataType: "json",
        timeout: 15000,
        headers: {"X-CSRF-Token": token, Accept: "application/json"},
        data: {
          board: payload.get("board"),
          user_flag: payload.get("user_flag") || "",
          multi_op: !isReply && files.length > 1,
          thread: payload.get("thread") || payload.get("thread_id") || "",
          image_count: files.filter(function (file) {
            return /^image\//i.test(file.type) || /\.(png|jpe?g|gif|webp|bmp|avif|heic|heif|jxl)$/i.test(file.name);
          }).length
        },
        success: function (result) {
          if (result && result.allowed === true) {
            sendPost(payload, files, firstAttempt);
          } else {
            alert(_("Could not verify upload eligibility. No files were sent."));
            resetFormState();
          }
        },
        error: function (xhr) {
          failed(xhr, payload, files, firstAttempt, true);
        }
      });
    }

    function failed(xhr, payload, files, firstAttempt, checking) {
      var message = parsedErrorMessage(xhr);
      var csrfFailure = isCsrfFailure(xhr, message);
      if (!checking && !files.length && xhr && xhr.responseJSON && xhr.responseJSON.banned) {
        fallbackToBrowserSubmit();
        return;
      }

      if (firstAttempt && csrfFailure) {
        refreshCsrfToken().done(function () {
          submit(payload, files, false);
        }).fail(function () {
          alert(checking ? _("Your tab is out of date. No files were sent.") :
            _("Your tab is out of date. Refresh the page and try again."));
          resetFormState();
        });
        return;
      }

      if (checking) {
        alert(message || _("Could not verify upload eligibility. No files were sent."));
      } else if (message) {
        alert(message);
      } else if (csrfFailure) {
        alert(_("Your tab is out of date. Refresh the page and try again."));
      } else if (xhr && xhr.status === 413) {
        alert(_("The upload exceeds the server request size limit."));
      } else if (xhr && xhr.status === 429) {
        alert(_("The posting rate limit has been reached."));
      } else if (xhr && xhr.status >= 400 && xhr.status < 500) {
        alert(_("Your post was rejected by the server. Refresh and try again."));
      } else if (xhr && xhr.status >= 500) {
        alert(_("The server hit an internal error while processing your post. Please try again in a moment."));
      } else {
        alert(
          _(
            "The server took too long to submit your post. Your post was probably still submitted. If it wasn't, we might be experiencing issues right now -- please try your post again later."
          )
        );
      }
      resetFormState();
    }

    function sendPost(payload, files, firstAttempt) {
      $(document).trigger("ajax_before_post", [payload, form]);

      $.ajax({
        url: ajaxPostUrl(form),
        type: "POST",
        dataType: "json",
        cache: false,
        contentType: false,
        processData: false,
        headers: {
          "Accept": "application/json",
          "X-CSRF-Token": payload.get("_csrf_token"),
          "X-Requested-With": "XMLHttpRequest"
        },
        xhr: function () {
          var xhr = $.ajaxSettings.xhr();

          if (xhr.upload) {
            xhr.upload.addEventListener("progress", updateProgress, false);
          }

          return xhr;
        },
        success: function (response) {
          posted(response, payload, files);
        },
        error: function (xhr) {
          failed(xhr, payload, files, firstAttempt, false);
        },
        data: payload
      });
    }

    function appendReply(replyPayload) {
      var existingReply = $("div.post#reply_" + replyPayload.id).first();
      if (existingReply.length || !replyPayload.html) {
        return existingReply;
      }

      var replyNode = $($.parseHTML(replyPayload.html, document, false));
      var $threadRefreshTarget = $("#thread-refresh-target");

      if ($threadRefreshTarget.length) {
        $threadRefreshTarget.append(replyNode);
      } else {
        var $thread = $("div.thread").first();
        if ($thread.length) {
          $thread.append(replyNode);
        }
      }

      return $("div.post#reply_" + replyPayload.id).first();
    }

    function linkReply(id) {
      try {
        history.replaceState(null, document.title,
          window.location.pathname + window.location.search + "#" + id);
      } catch (_error) {
        window.location.hash = id;
      }
    }

    function finishReply(response, payload, files) {
      clearPostFields(payload, files);
      resetFormState();
      maybeMarkWatchedThreadSeen(response);
      updateThreadPageState(response);
      dispatchAfterPost(response);
    }

    function posted(response, payload, files) {
      if (response && response.error) {
        if (response.banned && !files.length) {
          fallbackToBrowserSubmit();
        } else {
          alert(alertText(response));
          resetFormState();
        }

        return;
      }

      if (response && response.feedback_submitted === true && response.status === "ok") {
        $(form).find('textarea[name="body"]').each(function () {
          if (this.value !== payload.get("body")) return;
          this.value = "";
          this.dispatchEvent(new Event("input", {bubbles: true}));
          this.dispatchEvent(new Event("change", {bubbles: true}));
        });
        resetFormState();
        alert("Feedback submitted!");
        return;
      }

      if (!(response && response.redirect && response.id)) {
        alert(_("An unknown error occurred when posting!"));
        resetFormState();
        return;
      }

      if (!isReply) {
        dispatchAfterPost(response);
        document.location = response.redirect;
        return;
      }

      $submitInputs.val(_("Posted..."));

      var $reply = appendReply(response);

      if (!$reply.length) {
        finishReply(response, payload, files);

        linkReply(response.id);

        alert(_("Reply posted. Refresh to see it."));
        return;
      }

      var replyElement = document.getElementById(String(response.id)) || $reply[0];

      try {
        if (typeof window.syncBacklinksFromPost === "function") {
          window.syncBacklinksFromPost($reply[0]);
        }
      } catch (error) {
        console.error(error);
      }

      finishReply(response, payload, files);

      try {
        if (
          window.EirinchanFrontend &&
          typeof window.EirinchanFrontend.dispatchNewPost === "function"
        ) {
          window.EirinchanFrontend.dispatchNewPost($reply[0]);
        } else {
          $(document).trigger("new_post", $reply[0]);
        }
      } catch (error) {
        console.error(error);
      }

      window.requestAnimationFrame(function () {
        window.requestAnimationFrame(function () {
          linkReply(response.id);

          if (replyElement.scrollIntoView) {
            replyElement.scrollIntoView({ block: "start" });
          } else {
            $(window).scrollTop($reply.offset().top);
          }

          try {
            highlightReply(response.id);
          } catch (error) {
            console.error(error);
          }

          setTimeout(function () {
            $(window).trigger("scroll");
          }, 50);
        });
      });
    }

    $form.data("ajax-posting", true);
    $submitInputs.val(_("Posting...")).attr("disabled", true);
    start();
    return false;
  });
});
