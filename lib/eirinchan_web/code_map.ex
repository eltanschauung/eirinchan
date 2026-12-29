defmodule EirinchanWeb.CodeMap do
  @moduledoc """
  Guided reading paths. Each stop names a source file and a searchable anchor.
  Keep the examples independent of deployment settings and live records.
  """

  def paths do
    [
      path(
        "thread",
        "Open a thread",
        "GET /:board/res/:thread_id",
        "How does a URL turn into a page of replies?",
        "Follow a thread number from the address bar to the HTML your browser displays.",
        "A reply exists in the database but its text looks wrong. Where would you start?",
        "Check the thread summary first. If its body is correct, follow the template into PostComponents and PostView. A display bug can usually be fixed without rewriting stored posts.",
        "eirinchan_web/controllers/thread_controller_test.exs",
        [
          {"Route", "Match the URL", "lib/eirinchan_web/router.ex", "ThreadController, :show",
           "Phoenix matches the HTTP method and path. The board name and thread number become parameters. The browser pipeline also loads the session and theme.",
           "A request and its parameters"},
          {"Controller", "Assemble the page",
           "lib/eirinchan_web/controllers/thread_controller.ex", "def show(",
           "LoadBoard has already put the board and its settings on conn, the request record. The controller asks Posts for a summary, checks the canonical URL and collects backlinks.",
           "Board, thread summary and backlinks"},
          {"Query", "Find the replies", "lib/eirinchan/posts/thread_lookup.ex",
           "def get_thread_view(",
           "Posts.get_thread_view delegates here. The public number in the URL belongs to a board. The internal database ID links replies to their parent. Mixing the two can lead you to the wrong post.",
           "An opening post and ordered replies"},
          {"View", "Render the list",
           "lib/eirinchan_web/controllers/thread_html/post_list.html.heex", "@summary.replies",
           "HEEx combines HTML with Elixir expressions. The loop turns each reply into a post with identity, links and body. Both a full thread and its refresh use this list.",
           "HTML for the browser"}
        ]
      ),
      path(
        "reply",
        "Post a reply",
        "POST /post.php",
        "When does a reply become permanent?",
        "Trace the boundary between a request that can still fail and a saved post that needs publishing.",
        "A visitor sees an error, but their reply appears after a reload. Is a retry safe?",
        "Check for a committed post first. Publishing happens after the transaction. A second submission can produce a duplicate even when the first response never reached the browser.",
        "eirinchan_web/controllers/post_controller_test.exs",
        [
          {"Controller", "Read the form", "lib/eirinchan_web/controllers/post_controller.ex",
           "Posts.create_public_post(",
           "The HTML form and JSON endpoint converge on the same creation path. The controller combines submitted fields with trusted request context, then hands the work to Posts.",
           "Fields, board settings and request context"},
          {"Rules", "Admit the reply", "lib/eirinchan/posts/submission.ex", "defp admit(",
           "Read the stages from top to bottom. A locked thread, invalid body or failed abuse check can stop the request before expensive file preparation. The first failing stage explains the rejection.",
           "A prepared submission or an error reason"},
          {"Database", "Commit the post", "lib/eirinchan/posts/persistence.ex",
           "s.repo.transaction(",
           "Ecto is the Elixir library that talks to PostgreSQL. A transaction groups related database writes so a rollback can undo them together. Temporary files need their own cleanup.",
           "A stored post with a public number"},
          {"Publish", "Refresh the board", "lib/eirinchan/posts/submission.ex",
           "Build.publish_post(",
           "After commit, Submission invokes pruning and publication. Build coordinates the work that makes the new state visible. Follow this boundary for a saved reply missing from the index.",
           "Publication results for the caller"}
        ]
      ),
      path(
        "upload",
        "Upload a file",
        "POST /api/post/check → POST /api/post",
        "Why can an upload pass the first check and still fail?",
        "The browser can ask for an early decision. The server still has to inspect the actual file.",
        "The alert is misleading, but the file should still be rejected. Which layer changes?",
        "Keep the validation rule. Trace its reason into PostErrors and test both the early check and final submission. A different message should never grant permission.",
        "eirinchan/uploads_test.exs",
        [
          {"Controller", "Ask early", "lib/eirinchan_web/controllers/post_controller.ex",
           "def check_upload(",
           "The lightweight endpoint lets the browser ask whether it is worth sending the upload. It can return a reason before the entire file travels over the network.",
           "An advisory JSON response"},
          {"Rules", "Check eligibility", "lib/eirinchan/posts/upload_check.ex", "def check(",
           "This path checks what can be known from request data. Conditions can change before the actual post. Treat permission here as a hint with no lasting authority.",
           "An early decision for this request"},
          {"Media", "Prepare the file", "lib/eirinchan/posts/upload_preparation.ex",
           "def prepare_uploads(",
           "On submission, preparation gathers uploads and calls the media handling code. Follow Uploads.prepare for one file. The filename alone cannot establish what bytes it contains.",
           "Prepared media for persistence"},
          {"Response", "Explain a failure", "lib/eirinchan_web/post_errors.ex",
           "def error_status(",
           "An error reason is a short Elixir value such as :thread_not_found. The web layer translates it into an HTTP status and a message. Look here when the right rejection produces the wrong alert.",
           "Status and message on the error path"}
        ]
      ),
      path(
        "quotes",
        "Follow a quote",
        "GET /:board/res/:thread_id",
        "How does a quote find its parent thread?",
        "A reply can quote a post on another board. Follow the lookup once for the whole page.",
        "Why measure queries with 20 replies quoting the same target?",
        "A one-post test cannot expose one lookup per reply. Compare the query count as the list grows and check that two boards sharing a public number still produce different links.",
        "eirinchan/render_queries_test.exs",
        [
          {"View", "Collect posts", "lib/eirinchan_web/controllers/thread_html.ex",
           "def quote_links(",
           "The opening post and visible replies are collected together. This gives the renderer a chance to resolve all references before drawing each individual body.",
           "One list for this page"},
          {"Parser", "Read references", "lib/eirinchan_web/post_view.ex", "defp cross_links(",
           "The cross-board form >>>/art/42 includes a board and a public number. The renderer scans candidate bodies for these pairs. Plain local quotes use a separate lookup.",
           "Pairs such as art and 42"},
          {"Query", "Resolve parents", "lib/eirinchan/posts.ex", "def cross_quote_targets(",
           "The query deduplicates pairs, joins posts to boards and looks up the parent for replies. Keeping pairs together prevents a number on one board from matching another board.",
           "Post numbers, parent numbers and slugs"},
          {"View", "Build the links", "lib/eirinchan_web/post_view.ex",
           "defp render_cross_board_links(",
           "Each body now reads from a map of resolved URLs. A reply links to its parent thread with an anchor. An unknown target still gets a conventional fallback path.",
           "Clickable links in each post"}
        ]
      ),
      path(
        "refresh",
        "Refresh a thread",
        "GET /:board/res/:thread_id?fragment=1",
        "How can a refresh return no HTML?",
        "The browser can send a label for the version it already has. Follow how the server decides whether it needs to send a replacement.",
        "Two visitors see different (You) markers. Can their HTML be shared?",
        "Keep ownership local to each visitor. The shared cache holds the digest. A personalized response needs its own markers and version, even on a cache miss.",
        "eirinchan_web/controllers/thread_controller_test.exs",
        [
          {"Controller", "Request a fragment",
           "lib/eirinchan_web/controllers/thread_controller.ex", "fragment_request?(",
           "A fragment contains the part of the page that can change. This path skips building the full navigation shell and quick reply form while retaining the data needed for replies.",
           "A smaller set of render inputs"},
          {"View", "Compute a digest", "lib/eirinchan_web/fragment_hash.ex", "def prepare_posts(",
           "A digest is a short fingerprint of the rendered content. On a cache miss the renderer computes it and keeps the freshly rendered list available for this request.",
           "A digest and optional reusable markup"},
          {"Cache", "Separate shared data", "lib/eirinchan_web/fragment_cache.ex",
           "def fetch_with_result(",
           "ETS is an in-memory table inside the running Elixir system. Only the reusable value enters it. Request-local render work stays with the caller and disappears after the response.",
           "A cached fingerprint, never the visitor’s HTML"},
          {"Response", "Compare versions", "lib/eirinchan_web/public_controller_helpers.ex",
           "def fragment_not_modified?(",
           "After accounting for the viewer’s posts, compare the ETag with the browser’s If-None-Match header. A match returns 304 so the existing replies remain in place. A change returns fresh HTML.",
           "304 unchanged or 200 with a fragment"}
        ]
      ),
      path(
        "watch",
        "Watch a thread",
        "POST /watcher/:board/:thread_id",
        "How does the watcher know what you read?",
        "Trace a watch from the browser to a saved reading position and back to the menu.",
        "The unread count is right but the menu order is wrong. Where should you look?",
        "Compare the snapshot with the list drawn by assets/js/thread-watcher.js. Check the distinction between unseen mentions and ordinary replies before changing the database query.",
        "eirinchan_web/controllers/thread_watcher_controller_test.exs",
        [
          {"Route", "Choose an action", "lib/eirinchan_web/router.ex",
           "ThreadWatcherController, :create",
           "POST starts a watch, PATCH updates progress and DELETE removes a watch. The address can be the same because Phoenix uses the HTTP method to select an action.",
           "A board and public thread number"},
          {"Controller", "Resolve the target",
           "lib/eirinchan_web/controllers/thread_watcher_controller.ex",
           "ThreadWatcher.public_post(",
           "The controller resolves the board and post before asking the watcher to change state. It uses a server-recognized browser reference to identify whose list to change.",
           "A validated target for this browser"},
          {"State", "Remember progress", "lib/eirinchan/thread_watcher.ex", "def mark_seen(",
           "A watch stores a reading position. When reading advances, mark_seen receives an internal post ID. Mentions also have an acknowledgment path, so check both when a badge sticks.",
           "A saved reading position"},
          {"Read", "Build a snapshot", "lib/eirinchan/thread_watcher.ex", "def snapshot(",
           "A snapshot gathers the current watcher state for one browser. PublicControllerHelpers uses it for counts and board state. A snapshot can be read repeatedly without adding another watch.",
           "Watch summaries and badge counts"}
        ]
      ),
      path(
        "theme",
        "Choose a theme",
        "POST /theme → GET /:board",
        "Why can two visitors see different colors?",
        "Separate the saved preference, the available styles and the final choice for this board.",
        "Device Style works on one board but another always looks the same. What should you compare?",
        "Compare forced board styling, board defaults and instance defaults, then inspect the saved choice and color scheme. Only inspect CSS once you know which stylesheet was selected.",
        "eirinchan_web/controllers/theme_controller_test.exs",
        [
          {"Controller", "Save a choice", "lib/eirinchan_web/controllers/theme_controller.ex",
           "def update(",
           "The controller recognizes device as a preference and checks named themes against the registry. It handles the return path so the visitor can continue browsing.",
           "A preference for a later page request"},
          {"Pipeline", "Load the preference", "lib/eirinchan_web/router.ex", "Plugs.FetchTheme",
           "On a normal HTML request the browser pipeline runs before the page action. A plug is a small step that can enrich or stop a request. This is why several pages share theme behavior.",
           "A request with cookies and board context"},
          {"Registry", "List the options", "lib/eirinchan_web/theme_registry.ex", "def snapshot",
           "The registry supplies a consistent view of known styles and defaults. If a new style is missing from the picker, check registration and visibility before debugging its colors.",
           "Known themes and their defaults"},
          {"Selection", "Resolve the style", "lib/eirinchan_web/plugs/fetch_theme.ex",
           "def call(",
           "FetchTheme combines the registry with board settings and the saved preference. A device preference asks the site to choose light or dark. This decision is repeated as pages load.",
           "Theme data available to the layout"}
        ]
      ),
      path(
        "auth",
        "Authorize posting",
        "POST /auth",
        "What does the auth page actually grant?",
        "A posting grant, browser identity and moderator session answer three different questions.",
        "A visitor passes auth but a reply still fails. What should you inspect next?",
        "Check whether the next request carries the grant, then follow the posting guards and the returned reason. A valid grant still leaves board locks, bans and content validation in effect.",
        "eirinchan_web/controllers/ip_access_auth_controller_test.exs",
        [
          {"Controller", "Check for a ban",
           "lib/eirinchan_web/controllers/ip_access_auth_controller.ex", "Bans.auth_ban_board(",
           "The auth controller checks for an applicable ban. That branch can display the board’s ban page before password validation. Follow it separately from ordinary failed attempts.",
           "A ban response or permission to continue"},
          {"Rules", "Limit attempts", "lib/eirinchan/ip_access_auth_throttle.ex", "def acquire(",
           "The controller asks for a temporary slot before doing the authorization work. The slot is released afterwards. A busy or throttled request and an incorrect password are different outcomes.",
           "A bounded authorization attempt"},
          {"Access", "Decide admission", "lib/eirinchan/ip_access_auth.ex", "def authorize(",
           "The authorization module checks the submitted credential and configured policy. Keep that logic here so a change to the page design cannot silently change who qualifies.",
           "An authorization result"},
          {"Browser", "Return the grant", "lib/eirinchan_web/access_cookie.ex", "def put(",
           "On success the web layer writes an access cookie. Later posting checks can use the grant. Moderator access uses a separate authenticated staff session.",
           "A cookie for subsequent requests"}
        ]
      ),
      path(
        "reports",
        "Moderate a report",
        "POST /manage/boards/:uri/posts/:post_id/ban/browser",
        "Why does banning a post clear its report?",
        "Follow the specific browser action from a reported post to a committed moderation decision.",
        "Should a failed ban or a second post by the same author clear a report?",
        "Neither. The targeted post and its board determine scope. Test that the original report remains on failure and that reports on other posts survive a successful action.",
        "eirinchan/moderation_reports_test.exs",
        [
          {"Route", "Find the action", "lib/eirinchan_web/router.ex",
           "ManagePageController, :create_post_ban",
           "The browser form points to a URL with both board and post identifiers. A general ban entered without a target post follows a different path. Start with the exact form action.",
           "A specific moderation request"},
          {"Permission", "Check scope", "lib/eirinchan_web/controllers/manage_page_controller.ex",
           "def create_post_ban(",
           "The controller checks the ban permission, board access and target post. It also distinguishes the board containing the post from the scope selected for the ban.",
           "A moderator, a post and validated scope"},
          {"Database", "Record the ban", "lib/eirinchan/bans.ex", "def create_post_ban(",
           "The database transaction combines the ban insert and the report update. This keeps an unsuccessful insert from marking a report handled. Optional post deletion happens separately.",
           "One transaction covering both writes"},
          {"Reports", "Dismiss by post", "lib/eirinchan/reports.ex",
           "def dismiss_moderated_post(",
           "The helper uses the post’s board and internal ID. Other moderation paths can reuse it when they actually change a post. This is where to check which reports disappear.",
           "The targeted reports leave the open queue"}
        ]
      ),
      path(
        "build",
        "Publish a change",
        "Post transaction → Build → board index",
        "What if a post saves but the index stays stale?",
        "Follow the database queue when it is enabled. Configuration decides when queued work runs.",
        "What happens if the post transaction rolls back?",
        "The queued jobs roll back with the post because they share the transaction. For a successful commit with a stale page, compare the configured generation strategy with the pending jobs.",
        "eirinchan/build_test.exs",
        [
          {"Database", "Stage the work", "lib/eirinchan/posts/persistence.ex",
           "Build.stage_post(",
           "As part of saving a post, persistence asks Build to stage related work. This gives the post and any database jobs the same commit boundary.",
           "A pending decision inside the transaction"},
          {"Queue", "Choose the jobs", "lib/eirinchan/build.ex", "def stage_post(",
           "With the database queue active, a post affects both its thread and the board indexes. Build on load takes a different route. Look at database_queue? to see which applies.",
           "Thread and index jobs when enabled"},
          {"Publish", "Choose when", "lib/eirinchan/build.ex", "def publish_post(",
           "After commit, Build invalidates cached state on the database queue path. Deferred mode leaves jobs pending. The other queued path starts a worker to process them asynchronously.",
           "Pending work or a scheduled worker"},
          {"Worker", "Track completion", "lib/eirinchan/build.ex", "BuildQueue.mark_running(",
           "Follow one job from pending to running. The worker records completion or failure. Looking at these states separates a scheduling issue from a job that ran and failed.",
           "Job status and rebuilt output on success"}
        ]
      ),
      path(
        "browser",
        "Update the screen",
        "assets/js/auto-reload.js → thread fragment",
        "How do new replies appear without a reload?",
        "Start with the browser this time. Trace an update that returns changed HTML, then follow it back onto the screen.",
        "The network panel shows a 200 response with the new reply, but it never appears. What next?",
        "Look for a parse failure or a missing refresh target. Follow the adapter that updates this page type and check for JavaScript errors before changing the database query.",
        "javascript/auto-reload.test.mjs",
        [
          {"Browser", "Build a URL", "assets/js/auto-reload.js", "function fragmentUrl(",
           "The updater takes the page address and sets the fragment parameter. This tells the server which representation the browser needs. Check the request in the browser’s Network panel.",
           "A URL with fragment=1"},
          {"Controller", "Pick the response",
           "lib/eirinchan_web/controllers/thread_controller.ex", ":thread_fragment",
           "The controller can return a complete page, a fingerprint or a fragment. When the replies changed, the fragment branch returns a small HTML document for the updater.",
           "HTML for the changed region"},
          {"Template", "Mark the target",
           "lib/eirinchan_web/controllers/thread_html/thread_fragment.html.heex",
           "thread-refresh-target",
           "The HTML gives the reply container a stable ID. The browser and template must agree on that name. Changing it can break updates even if the page looks right at first.",
           "A named region with reply markup"},
          {"Browser", "Apply the change", "assets/js/auto-reload.js",
           "adapter.apply(fragmentDocument)",
           "The updater parses the response into a document, synchronizes the global message and passes the result to the page adapter. The adapter knows which elements need replacing.",
           "An updated page without full navigation"}
        ]
      ),
      path(
        "staff",
        "Protect this page",
        "GET /codemap",
        "Why can a moderator open this map?",
        "Use this very page to learn how a browser request proves identity and how the server checks authority.",
        "Would hiding the link from a janitor be enough?",
        "No. A visitor can type the URL directly. Test the route with no session, an expired session, a janitor, a moderator and an admin. Only the last two should receive the map.",
        "eirinchan_web/controllers/code_map_controller_test.exs",
        [
          {"Session", "Restore identity", "lib/eirinchan_web/plugs/fetch_current_moderator.ex",
           "def call(",
           "The browser pipeline reads the stored staff session and rechecks the moderator record and session validity. Successful checks put the current moderator into conn.assigns.",
           "A verified moderator or no staff identity"},
          {"Gate", "Require login", "lib/eirinchan_web/plugs/require_moderator.ex", "def call(",
           "This plug halts a request without a verified moderator. A 401 means the browser lacks a usable staff login. The controller action never receives the request.",
           "401 or an authenticated request"},
          {"Role", "Check the rank", "lib/eirinchan_web/plugs/require_moderator_role.ex",
           "ModeratorPermissions.rank(",
           "The required role is mod. ModeratorPermissions orders janitor below mod and admin above it. A signed-in janitor therefore receives 403. Board actions can require additional checks.",
           "403 or permission to render"},
          {"View", "Render the map", "lib/eirinchan_web/controllers/code_map_controller.ex",
           "def show(",
           "The controller selects a fixed reading path from CodeMap.paths. The template describes the source tree using curated examples. No live posts or account records are displayed.",
           "An HTML document with caching disabled"}
        ]
      )
    ]
  end

  defp path(id, name, route, question, summary, exercise, answer, test, steps) do
    %{
      id: id,
      name: name,
      route: route,
      question: question,
      summary: summary,
      exercise: exercise,
      answer: answer,
      test: "test/" <> test,
      steps:
        Enum.map(steps, fn {layer, title, file, anchor, description, output} ->
          %{
            layer: layer,
            title: title,
            file: file,
            anchor: anchor,
            description: description,
            output: output
          }
        end)
    }
  end
end
