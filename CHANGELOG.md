# Changelog

All notable changes to AgentController are documented here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/); versions follow
[Semantic Versioning](https://semver.org/).

## [Unreleased]

## [4.0.0] - 2026-12-07

Full Day-1 entropy reduction and schema-first overhaul across macOS, Windows, Linux, iOS, and agent integrations. See [`docs/adr/ADR-001-v4-contract-and-architecture.md`](docs/adr/ADR-001-v4-contract-and-architecture.md) for the complete architecture decision record.

### Breaking Changes
- **Retired legacy bash MCP bridge:** deleted `Scripts/agentcontroller-mcp-bridge.sh` and removed the inline bash fallback. All MCP clients on macOS now connect through the compiled `~/.agentcontroller/bin/agentcontroller mcp` bridge.
- **Deduplicated the desktop tool surface (still 52 tools):** dropped duplicate `describe_screen` (use `snapshot`) and `drag_drop` (use `swipe`), and added `list_tabs` and `close_tab` for browser tab inspection and cleanup.
- **Unified parameter schemas across all three desktop backends (`contracts/desktop-tools.json`):**
  - `timeout` is now in seconds everywhere (replacing `timeoutMs` on `wait_for_element` and `assert_*`).
  - `assert_value` uses `expected` and `matchMode` (`equals` | `contains`).
  - `scroll` uses `deltaX` and `deltaY` (no `scope` parameter).
  - `read_all_text` returns a string array with an optional `role` filter.
  - `run_app_code` uses `code` consistently across WebKit, CDP, and Blender.
  - `screenshot_window` and `screenshot_element` default to `maxWidth: 1280` and `quality: 0.75`.
  - Windows and Linux implement 47 operations natively and return explicit unsupported errors for five macOS-only operations (`reset_app_state`, `start_recording`, `stop_recording`, `list_tabs`, `close_tab`).

### Added
- **Canonical contract and deterministic docs:** added `contracts/desktop-tools.json`, `Scripts/generate-tools-doc.py` (generating `docs/TOOLS.md`), and `Scripts/arch-guardrails.sh` to enforce SwiftPM module boundaries, retired-file absence, and focus-guard self-tests in CI.
- **Browser tab control:** added `list_tabs` and `close_tab` on macOS (Safari, WebKit, and CDP), plus `fullPage` and `outputPath` options on `screenshot_window` and `screenshot_element`.
- **Ergonomic target resolution:** all app-targeted desktop calls accept integer `pid` as an alias for `app`, and calls passing `elementId` auto-resolve the owning application.
- **Antigravity integration parity:** added `Integrations/antigravity/` (`install.sh`, `autonomy-rule.md`, `README.md`) sharing the single canonical `Integrations/claude/hooks/focus-guard.py`.
- **Session telemetry auditor:** added `Scripts/audit-sessions.py` to mine Claude Code and Antigravity transcripts for MCP tool failure rates and friction patterns.
- **Expanded automated tests:** added App and CLI Swift test coverage, deep JSON-schema parity tests in `Linux/tests/`, a Node unit test suite in `iOS/`, and macOS `ax-scan.m` compilation in CI.

### Changed
- **Core Swift architecture (`Sources/CoreJSON`):** extracted leaf `CoreJSON` module to sever the `AccessibilityEngine -> MCPServer` inversion and remove the phantom `ScreenCapture -> AccessibilityEngine` dependency; unified `LoopbackClient`, atomic `~/.agentcontroller/mcp-endpoint.json`, `OnceLatch<T>`, and `AgentControllerPaths`.
- **Unified routing and web driver (`Sources/MCPTools`):** collapsed 4-hop routing into `TargetResolver` + unified `HandleRegistry`, extracted shared `WebPageDriver`, JS DOM library, and `Polling.until`.
- **Modularized iOS server (`iOS/src/`):** decomposed the monolithic `mcp-server.ts` into domain modules under `iOS/src/tools/` with clean `DeviceClient` typing across the 36 tools.
- **Hardened `build.sh`:** compiles with `-Xswiftc -warnings-as-errors`, runs preflight guardrails and `--check` mode, performs an atomic `Contents` swap in `/Applications/AgentController.app`, and surfaces `npm` build errors instead of silencing them.

### Fixed
- **macOS core & runtime:** fixed `AppState.swift` `#ImplicitStrongCapture` build error, hardened `HTTPServer` (strict `Content-Length`, EOF, method/path/JSON error handling), fixed `FocusWatcher` PID leaks, `InputSimulator` cancellation, `WindowCapturer` error parity, `WindowRecorder` shutdown race, `type_text {append: true}`, non-mutating `assert_not_visible` handle preservation, `WebKitPage.waitForLoad` generation token, WebKit selector interactions, `WebCDPBackend` eviction/tab-leak/Edge-vs-Chrome routing, `ScrollTools` float deltas, `WindowTools` single-axis bounds guard, and `FlowTools` time budgets.
- **iOS backend:** fixed `device-discovery` `localhost:8100` WDA cache poisoning, `wda-client` `describePoint` frame/rect handling, serialized `ax-scan-client` with proper `READY` framing, fixed `ax-scan.m` (`x_start == 0`, dynamic buffer, scan timeout), routed all simulator calls through `resolveActionUdid`, cleared caches on `shutdown_simulator`, and cleaned `get_screenshot` temporary files.
- **Linux and Windows routing:** fixed `CapabilityRecord.handles` / `CapabilityProbe.Handles` so CDP and Blender backends only intercept operations they actually support instead of hijacking unrelated desktop calls.

### Security
- **Hardened `focus-guard.py` hook (86 self-tests):** closed focus-stealing bypasses (trailing-comment-only `agentcontroller:allow-focus`, double-quoted `$(...)` and backtick substitutions, `osascript` heredocs / here-strings `<<<` / piped stdin / `<` redirects / `.scpt` files, case-insensitive `Simulator.app` paths / joined `-aSimulator` / `tel:` and `sms:` URI schemes, wrapper commands `env`/`sudo`/`nice`/`timeout`/`xargs`/`bash -c`/`find -exec`) while eliminating false positives inside `display dialog` strings.
- **Hardened iOS viewer & WebKit/CDP `run_app_code`:** enforced `Origin`/`Host` validation and fixed URIError/socket/interval leaks in `iOS/src/viewer/server.ts`; added per-origin consent, async wrapping, stack reporting, and payload size caps to `run_app_code`.

## [3.3.1] - 2026-11-16

### Security
- **A page could make the WebKit view load `file:`, `data:` or custom-scheme URLs it could not open
  itself.** `window.open` and `target=_blank` were turned into an app-initiated load of whatever URL the
  page gave, which skips the checks WebKit applies to a page's own navigation: with the persistent
  store that was a way to read local files into the agent's context. Now a popup opens only `http(s)`,
  and every navigation the page starts (links, `location`, redirects, subframes) passes a policy:
  main frames stay on `http(s)` or `about:blank`, `file:`, `data:`, `blob:` and custom schemes are
  cancelled and listed as `blocked` in the next result, subframes may not load `file:` unless the agent
  opened a file page. The only way onto a `file:` or `data:` URL is the tool caller's own call with the
  new `allowFile:true`; `open_url` refuses them otherwise (and any other scheme, and any `about:` URL
  other than `about:blank`), and a `file:` page reads only its own folder.
- Downloads are refused (attachments and responses the view cannot show), camera and microphone
  requests are denied, Web Inspector is off unless `AGENTCONTROLLER_WEBKIT_INSPECTABLE=1`, and the
  view answers no authentication or TLS challenge itself (certificates are checked).

## [3.3.0] - 2026-11-16

### Added
- **`browser:"webkit"`: an off-screen WebKit view inside AgentController, for Safari-like pixels of a
  local page.** A page loaded with `open_url {url, browser:"webkit"}` renders in a `WKWebView` the app
  keeps in a borderless, invisible window parked off every display: no window on any Space, no focus,
  no Dock or menu effect, and no Apple Event to the user's Safari. `snapshot`, `describe_screen`,
  `find_elements`, `wait_for_element`, `assert_visible` / `assert_not_visible`, `click`, `double_click`,
  `type_text`, `send_shortcut`, `scroll`, `read_text`, `read_all_text`, `run_app_code`,
  `screenshot_window`, `screenshot_element` and `set_window_bounds` / `get_window_bounds` (the viewport
  size) take `browser:"webkit"` (or `app:"webkit"`), alone or as steps of `run_steps`; no new tool names.
- Options on any call that names WebKit: `width` / `height` (viewport in CSS pixels, default 1440 x 900),
  `colorScheme` (`light`, `dark`, `system`) so `prefers-color-scheme` follows, `deviceScaleFactor`
  (default 2), `profile` (its own persistent cookie and storage store, so a login made on a local page
  survives between calls and restarts) and `page` (several views per profile). They stay until changed.
- The page reports itself visible (`document.hidden` false) and runs timers and animation frames at full
  rate, so dashboards that poll keep updating. Measured: WebKit reports `hidden` for any window that is
  not ordered in or that macOS counts as occluded, so the view is ordered in off screen with occlusion
  detection switched off through a private WebKit call, and a user script forces visibility where that
  call is missing (the result says when it had to fall back).
- While a WebKit page exists the app holds a process activity (no App Nap, no timer coalescing) and
  says again that each page is visible whenever the Space or display changes, and on every call.
  Measured on a prototype: a page left running for hours dropped from 10 timer ticks/s to 1 about 20
  minutes in, while the user moved between full-screen Spaces.
- Clicks and keys are trusted events sent straight to the view, without moving the cursor or taking key
  focus. A failed load is an error, never a screenshot of a blank page. Element ids belong to one
  snapshot of one document and are refused after a navigation ("call snapshot again"). Idle pages are
  closed after ten minutes and at most six are kept.
- `NSAllowsArbitraryLoadsInWebContent` in Info.plist so the view can load plain `http` pages beyond
  loopback; it applies to web content only.

### Changed
- The server instructions, the Claude block, the skill and the fail-fast messages for a Safari window
  that is full screen or on another Space now point local pages at `browser:"webkit"`; real Safari
  stays for pages that need the user's logins.

## [3.2.1] - 2026-11-16

### Fixed
- **3.2.0's fresh Safari window broke `snapshot` and `read_all_text` with `url` while the user was in a
  full-screen Space.** Measured on a real Safari whose windows were on another desktop Space, with the
  user in a full-screen Space: a scripted `make new document` takes no focus and does not change the
  Space, but the new window lands on Safari's own desktop Space, off screen, so it can no more be
  captured than the user's. 3.2.0 then closed it and returned an error, where 3.1.6 had read the page
  through accessibility. Now a fresh window that lands off screen is closed, the page goes in the usual
  way (a tab of the user's window, readable through accessibility), the result says why, and no new
  window is tried for a minute so a window is not opened and closed per call. A missing Automation
  grant or a slow Safari fall back the same way. Pixels and a width for such a page need
  `headless:true` until the user is on the Space Safari's windows are on.
- The fail-fast messages of the capture and resize tools now say that a new window only lands on the
  Space the user is looking at.

## [3.2.0] - 2026-11-16

### Added
- **A Safari window that is full screen or on another Space no longer takes the agent's pages.**
  `open_url` and every call that opens a page by `url` with Safari (`snapshot`, `describe_screen`,
  `screenshot_window`, `read_all_text`) added the page as a tab of Safari's front window. When that
  window is full screen or sits on another Space, accessibility still reads it, but ScreenCaptureKit
  has no surface for it and it cannot be resized, so an agent doing responsive QA could not take a
  screenshot or set a width. The server now opens a NEW normal Safari window in the background
  (a scripted `make new document`: a window of its own, not a tab), loads the page there and says
  so in the result (`window` id, `freshWindow`, and the reason). Focus Guard is told about the hand-off,
  so a Safari that came forward anyway would be undone and reported. The window is the server's: later pages
  navigate its current tab instead of opening another window, and `snapshot`, `read_all_text`,
  `screenshot_window`, `screenshot_element`, `start_recording`, `scroll_until_visible` and
  `set_window_bounds` on Safari act on it for as long as the user's front window cannot be captured.
  Detection reads accessibility only: `AXFullScreen`, and absence from `kAXWindows` (which macOS limits
  to the active Space) for a window that is not minimized. The user's own window is never scripted,
  closed, resized or taken out of full screen; the only window this code ever closes is one it opened
  that turned out unusable. While the user is looking at their full-screen Safari, nothing is opened:
  the call says so instead of risking a Space switch. Safari Technology Preview takes the same path.
  Chromium browsers are unchanged (a Chrome with a debug port already gets hidden background tabs).
- **First use asks macOS once for Automation access to Safari.** The window is opened with an Apple Event,
  so the app now carries `NSAppleEventsUsageDescription` and the `com.apple.security.automation.apple-events`
  entitlement. Until it is allowed, the call returns the System Settings path to allow it and opens nothing.

### Fixed
- **`build.sh` bundled a stale binary.** It copied the app from
  `.build/arm64-apple-macosx/release`, where the current toolchain (macOS SDK 27.2) no longer writes, so a
  rebuild signed and installed the previous build's code with the new Info.plist. It now asks SwiftPM where the products are
  (`--show-bin-path`) and stops if the app is not there.
- **`screenshot_window`, `screenshot_element` and `start_recording` fail at once on a Safari window on
  another Space, and `set_window_bounds` on a full-screen or off-Space one,** with what to do (call
  `open_url` or pass `url`), instead of "has no capturable content" or a bare "could not be completed".
  A full-screen window the user is looking at still captures.

## [3.1.6] - 2026-10-16

### Fixed
- **The iOS server lists only the iPhones and iPads it can reach.** devicectl reports every
  device ever paired with the Mac, and the ones with no connection were listed as USB, so a Mac
  with two phones on a cable reported eight devices (a Watch and colleagues' phones among them),
  `get_execution_context` was always ambiguous and an agent could pick a phone that isn't
  there. Devices on a cable now come first, then the ones on the network.

## [3.1.5] - 2026-10-16

### Fixed
- **Switching to Safari right after an agent opened a page there is the user's choice again.**
  3.1.2 counted any browser coming forward within 3 s of a hand-off as the hand-off's doing,
  ahead of the check for the user's own click or key, so Focus Guard pulled a user who went to
  look at the page back to their previous app. Only Chromium browsers, which come forward by
  themselves when handed a page, now override that check, and only for the one activation that
  follows the hand-off.

## [3.1.4] - 2026-10-16

### Security
- **The bundled iOS server's dependencies are patched.** GitHub reported 20 advisories against
  `iOS/package-lock.json`, all in runtime dependencies that ship inside the app: `proxy-addr`
  (critical: IP spoofing through an IPv4-mapped IPv6 trust subnet, under the viewer's Express
  server), `fast-uri`, `@modelcontextprotocol/sdk`, `@grpc/grpc-js`, `hono`, `ip-address` and `qs`.
  `npm audit fix` moved each to its patched release within the declared ranges (lockfile only);
  `npm audit --omit=dev` reports none. The server's tools and behaviour are unchanged.

## [3.1.3] - 2026-10-16

### Security
- **The router's private arguments cannot come from a client.** 3.1.2's `_cdpPort` pins the CDP
  backend to the port the router matched to the named browser; a client that sent it itself could
  pin any local port past that match. `_cdpPort` and `_pageURL` are now dropped from every incoming
  call, and the backend checks again, where it opens the socket, that a Chromium browser of this
  user holds a pinned port. A listener of another account was already refused at connect.

## [3.1.2] - 2026-10-16

### Fixed
- **Chrome pages no longer go through LaunchServices.** `snapshot`, `read_all_text`,
  `describe_screen` and `screenshot_window` with `app:"chrome"` + `url`, and `open_url` in Chrome,
  handed the page to `NSWorkspace.open` even when that Chrome publishes a debug port. Chrome
  ignores background opens: it came to the front on every call (Focus Guard pulled it back) and
  every call left one more tab that the 6-tab cap never counted, because only tabs opened over CDP
  are known to be the agent's. Measured on a real Chrome: three snapshots, three new tabs, three
  focus steals. When the named (or default) browser's own process holds a DevTools port, the page
  now goes in over CDP as a hidden background tab: no LaunchServices, no activation, the agent's
  tabs reused and capped, pinned to that port (never moved to the private headless Chromium,
  which has none of the user's logins). The port is matched by the owner's bundle id, so a Chrome
  running from its code-sign clone counts. The 3.1.0 end-to-end tests called the backend directly
  and skipped this path; the new ones enter through the tool registry, as the MCP handler does,
  and fail if a page reaches LaunchServices.
- **Safari: a page already in the front tab is not opened again.** Every navigating call with a
  url added a tab to the user's window (`snapshot` then `read_all_text` on one page left two).
  Only the same document is reused (fragment and trailing slash aside), never another page.
- **Focus Guard names the right culprit.** A browser that comes forward right after this server
  handed it a page is undone even while the user is typing, and the warning says the server's
  hand-off did it. It said "a channel outside this server", which reads as the agent's fault.
- **Selector calls that name a Chrome page** (`find_elements`, `wait_for_element`, `assert_*`
  with `app:"chrome"` + `url`) act on the tab the snapshot opened instead of finding it claimed
  and failing.

### Changed
- `open_url` into a background Chrome tab answers `"backend": "cdp"`, `"tab": "background"`.

## [3.1.1] - 2026-10-15

### Fixed
- **The focus-guard hook fails open.** 3.1.0 registered it as `python3 <kit>/focus-guard.py`;
  a PreToolUse hook that exits 2 blocks the call and Python exits 2 on a missing script, so a
  deleted kit, or the instant the app swaps it, would have blocked every shell command in every
  Claude session. It now runs through `/bin/sh … ; exit 0` and still denies through its JSON
  reply. `install-claude --check` reports the 3.1.0 registration as outdated and
  `install-claude` replaces it.

## [3.1.0] - 2026-10-15

A week of real Claude Code sessions showed agents asking the user for things AgentController
could do, avoiding it, or finding it disconnected. This release fixes the causes.

### Added
- **Claude Code autonomy pack.** `agentcontroller install-claude` registers both MCP servers and
  installs a managed `~/.claude/CLAUDE.md` rule (use AgentController first, in the background;
  ask the user only for 2FA, captchas, payments, missing secrets or irreversible actions), the
  `agentcontroller` skill with playbooks (dashboard keys, CLI/OAuth logins, forms, desktop apps,
  devices) and a `PreToolUse` hook that refuses focus-stealing shell commands. `--check` verifies
  the whole chain; `--uninstall` removes it. Changed files are backed up first.
- **One pack.** The app bundle carries the CLI (compiled bridge), the Claude Code kit and the iOS
  MCP server, and installs them under `~/.agentcontroller/` at launch, so a DMG install has
  everything. `build.sh` runs the Claude Code setup too.
- **Autonomy in the server instructions.** Both servers now open their MCP instructions with the
  same mandate, so any client reads it.
- `run_app_code` documents `headless`.

### Fixed
- **The bridge starts a dead app itself.** It used to answer "launch the menu bar app first",
  which agents read as "ask the user", and a session that started while the app was down kept the
  server failed. Both bridges now start it with `open -g -j` (background, hidden), wait for its
  endpoint and deliver the request. One launch across all sessions (shared lock), none when it is
  already running, and the app ignores reopen events for 15 s after launch, so a race never
  shows its window.
- **Bare browser calls act on the page you just opened.** After `open_url`/`snapshot {url}`, a
  call naming only the browser read a different tab (the opened one is claimed by its own
  session). It now follows the page that session last drove, per Claude session.
- **Agents no longer pile up tabs in your Chrome.** A page on a site where a tab this server
  opened is free is loaded into that tab instead of a new one, and at most 6 tabs it opened stay
  open (least recently used closed first, never one whose page is visible). Your own tabs are
  never counted or closed.
- **Single-page apps are read after they render.** A snapshot taken right after a page opens
  waits briefly (once per page) while the tree is still a near-empty shell.
- **Idle CPU.** The status dot's pulse ran as a SwiftUI `repeatForever` animation that rebuilt
  the window's display list every frame, even with the window closed: about 30% of a core,
  forever. It is now a Core Animation layer animation that costs the app nothing.
- **Oversized batches.** A `run_steps` reply over 80k characters is trimmed largest step first,
  with a hint, instead of being refused by the client.
- **Physical iPhones.** A device UDID (`00008110-…`) given to the desktop server got "Missing
  required parameter: target"; it now names the iOS server tools to use.
- **iOS server:** every tool has a deadline (a wedged WebDriverAgent cost one session a 30-minute
  hang); swipes accept `startX/endX` and `x1/x2`; it no longer tells agents to ask the user which
  device to use or to open the viewer; a health check can skip the simulator prewarm.
- Focus Guard and `run_app_code` errors now name the background-safe alternative instead of
  "stop and ask the user".
- `docs/TOOLS.md` descriptions for `open_url`, `reset_app_state` and `start_recording` match the
  source again (the contract check failed on 3.0.0).

## [3.0.0] - 2026-10-06

### Changed
- **Redesigned app window.** Live status pill with the server port, stat tiles (tool
  calls, uptime, default browser), permission rows with clear Granted / Enable states, a
  Focus Guard card that explains itself in full, a live recent-activity feed, and a
  Connect card with working copy buttons for the bridge command and `.mcp.json` (the old
  window truncated the snippet to `{…`). The version now sits under the logo.
- **Menu-bar popover** replaces the plain menu: live status, counters, Focus Guard switch,
  the last few tool calls, and a shortcut into the full window.
- Filled buttons use a deeper teal that meets 4.5:1 contrast with white text; the
  status item has a real accessibility label instead of its SF Symbol name.

### Security
- The Chrome debug-port WebSocket is pinned to `ws://127.0.0.1:<probed port>`, and the
  port is trusted only when this user owns the listener; previously the process on the
  port chose where the agent's typed text, page content and JS went.
- Web element ids carry the page's document id, so an id cannot act on a different
  site's page after a cross-site navigation.
- Out-of-range numbers from an agent or a debug port no longer crash the server.
- The bearer token rotates whenever the listener is rebuilt, and all loopback traffic
  (CLI, CDP, Blender) bypasses system proxies.
- The MCP bridge and CLI send nothing (no token, no request) to a port unless one of this
  user's processes is listening on it; the port file can only name a loopback port
  (`80@attacker.example` used to redirect the token); the bash bridges no longer put the
  token in curl's arguments, where `ps` shows it to every account.
- CDP re-verifies the debug port's owner at every connect and confirms the far end of the
  established socket belongs to this user before sending any agent data.

### Breaking (since 2.x)
- `run_steps` result entries are `{tool, isError, result, notices?}` (no nested MCP
  envelope, no `step` field).
- A URL with no browser named opens in the user's default browser, not a headless
  Chromium; pass `headless:true` for the old behaviour.
- App-scope searches skip the menu bar unless `includeMenus:true` or an `AXMenu*` role;
  menu paths need an exact final item.

## [2.9.0] - 2026-10-06

### Fixed
- **"Use Safari" no longer ends up in Chrome.** Three causes, all removed: an explicit
  `app` now beats `url` (it used to be discarded, turning every web call into a headless
  Chromium session); `open_url` opens the user's default browser or the one named in
  `browser` instead of always launching Chromium; and the server instructions no longer
  tell the agent "URL = headless Chromium" — they state that a named browser is binding
  and name this Mac's actual default browser.
- **Snapshots of web pages were unusable.** WebKit puts `AXShowMenu` /
  `AXScrollToVisible` on every node, so 'interactive' kept ~2,300 elements (262 KB) of a
  GitHub page. Incidental actions are now ignored, results are capped (`maxElements`,
  default 500, with `truncated`), and browsers walk to depth 40 so page content appears.
- `assert_not_visible` could pass without looking (mistyped selector, hung or quit app).
- `type_text` could clear the user's focused document with Cmd+A / Delete.
- Esc / `notifications/cancelled` now stops running tools, including `run_steps`.
- A hung app cost ~6s per attribute read (3 retries of a 2s timeout); now 2s once, then
  a per-app stall breaker fails the rest of the walk fast.
- CDP: the page reloaded on nearly every call; one headless Chrome leaked per URL;
  pages over 1 MiB killed the socket; concurrent calls stole each other's replies;
  `headless:true` could attach to and navigate the user's own Chrome tab.
- iOS: every idb call was rejected (`--udid` placement), `booted` never resolved, and
  screens over ~170 elements always timed out on a full pipe.
- Timeouts that never fired (Blender socket `timeval` EDOM, uncancellable WebSocket
  receives), `scroll_until_visible` spinning, menu leaf fuzzy-matching the wrong item,
  window tools blocking the main thread, error responses without an `id`, NaN frames
  blanking a whole snapshot, `build.sh` leaving an empty app bundle under App Management.

### Added
- **Real-browser routing.** `snapshot` / `screenshot_window` / `read_all_text` with
  `app:"Safari"` (or `browser:`) plus `url` open the page in that browser in the
  background, wait for it to load, and drive the real window with the user's logins.
  No browser named → the default browser. `headless:true` with no browser named → the
  private headless Chromium. The 2.8.0 `safari:<url>` form still works.
- **Compiled MCP bridge**: `agentcontroller mcp` (~1 ms per call vs ~40 ms for the bash
  bridge). The bash bridge stays installed as a fallback.

### Changed
- `run_steps` results are flattened to `{tool, isError, result, notices?}` (~30% smaller).
- App-scope searches skip the menu bar unless `includeMenus:true` or an `AXMenu*` role.
- Menu paths need an exact final item; ambiguous or missing items list the candidates.
- Snapshot does ~5-9x fewer AX calls; screenshots capture at final size; window
  enumeration is cached for 2.5s.

## [2.7.0] - 2026-09-15

### Added
- **Dynamic backend router.** One MCP surface for native apps, web pages, Chromium, Blender, and iOS simulators. `inspect_capabilities` probes identity (bundle ID / PID / URL / UDID) and handshakes native sockets; `snapshot` / `click` / `type_text` / `run_app_code` then use CDP compact a11y refs, bpy, idb/WDA, or AX without the agent picking Playwright vs accessibility. Asks only for multi-instance, missing add-on, or code-exec consent. Headless Chromium when no user session is needed; attach to `--remote-debugging-port` when one is. macOS stays background (AX / `postToPid`); HID/focus remains the escape hatch.
- **`run_app_code`.** One script is the batch for Blender Python and in-page JavaScript. First use per backend requires `consent:true`.
- **`run_steps` omits nested screenshots by default** (`includeNestedMedia:true` to keep them) so a batch is not one JPEG per click.
- **Linux MCP stdio backend.** `Linux/` is a Python 3.11+ stdio server
  (`agentcontroller-linux`) that registers the same 52-tool desktop contract as
  macOS and Windows. Accessibility goes through AT-SPI (optional system
  PyGObject, lazy-imported so headless CI still imports the package). X11
  screenshots use ImageMagick `import`; Wayland uses `grim`. AT-SPI actions and
  editable text run first; global pointer/keyboard fallbacks require explicit
  `foreground:true` and restore prior focus. `reset_app_state`, `start_recording`,
  and `stop_recording` return explicit MCP `isError` results rather than silent
  no-ops. 49 native tools, three honest unsupported responses. Child processes
  are always argv lists; the server never opens a listening socket.
- **`perform_action` on Linux.** The AT-SPI Action interface backs the same
  escape hatch macOS and Windows gained in 2.6.0: called without `action` it
  lists each advertised action with the toolkit's own description; called with
  one it validates against the advertised list and refuses disabled controls.
  All three desktop backends now register the same 52-tool contract.

## [2.6.0] - 2026-08-16

### Added
- **A standalone `agentcontroller` CLI.** The tools were reachable only through an
  MCP client, which put a whole class of user out of reach: a shell script, a
  CI step, a Makefile, or a person poking at an app. The CLI covers the same 50
  tools with no client in the loop — `agentcontroller snapshot
  app=com.apple.TextEdit`, `agentcontroller tools menu`, `agentcontroller
  describe navigate_menu`. `build.sh` installs it to
  `~/.agentcontroller/bin/agentcontroller` (not `/usr/local/bin`, which is
  root-owned and would put a sudo prompt in the middle of every build).

  It is a **client of the running app**, not a second implementation. There is
  one Accessibility grant, one Screen Recording grant and one Focus Guard, and
  they belong to the menu-bar app; a CLI that drove AXUIElement itself would
  need its own TCC grants and would sit outside Focus Guard. Verified: a
  Focus-Guard-refused `activate_app` is refused identically through the CLI.

  Arguments are typed from each tool's own `inputSchema` rather than guessed
  from the text, because guessing gets the one case that matters wrong — every
  tool declares `app` as a string, a PID typed at a shell looks exactly like a
  number, and a numeric `app` resolves to nothing at all. `key:=<json>` passes
  literal JSON for arrays and objects. Exit codes are the contract that makes it
  scriptable: 0 for a tool that did what it was asked, 1 for one that ran and
  reported failure, 2 for a usage or transport problem.
- **`perform_action`, an escape hatch to the platform's own accessibility
  layer** (50 tools, both desktop backends). Controls the dedicated tools cannot
  drive — steppers, sliders, combo box entries, anything needing AXConfirm or
  AXPick — had no route at all. Called without `action` it *lists* what the
  element supports, each name with a plain-language gloss, plus role, subrole
  and current value; called with one of those names it performs it.

  This is the one tool whose vocabulary is deliberately not portable: macOS
  speaks accessibility action names (`AXPress`, `AXIncrement`), Windows speaks
  UI Automation pattern actions (`Invoke`, `Toggle`, `Increment`). Translating
  between them would restore exactly the ceiling the tool exists to remove.
  Discovery mode is what keeps that usable. Two failures are reported rather
  than performed: an action the element does not advertise returns the list of
  ones it does, and an action on a disabled control errors instead of silently
  no-opping.

### Changed
- **`Scripts/check-tool-contract.sh` also guards SwiftPM product names and reads
  only the current section of the CHANGELOG.** Two things the tool-name contract
  did not cover, both found by hitting them. macOS is case-insensitive and
  SwiftPM writes every product into one directory, so a CLI product named
  `agentcontroller` *is* the file `AgentController` — the app product overwrote
  it, and the symptom was the CLI hanging forever because the binary being
  invoked was the menu-bar app starting a SwiftUI run loop. `swift build`
  succeeds either way and CI's Linux runners are case-sensitive, so nothing
  could have caught it; the check compares names, which works everywhere.
  Separately, the count check treated the 2.0.0 entry's "49 tools" as a live
  claim — it is a record of what 2.0.0 shipped, and editing it to match today's
  registry would falsify the history the file exists to keep. The check now
  stops at the second version heading.

Every change here is the same bug wearing a different hat: a tool reported
success while nothing had happened. That is the worst possible answer for an
agent's control loop, because there is no signal to retry differently — the run
continues on a false premise until something much later fails for an unrelated
reason. All five were found by driving real apps, and each fix was verified
against the same repro that exposed it.

### Fixed
- **`navigate_menu` no longer reports success for a disabled menu item.**
  `AXUIElementPerformAction(AXPress)` returns `.success` on a greyed-out item,
  so pressing one looked identical to pressing a live one. Preview with no
  document open: `Tools > Rotate Left` and `File > Print…` both returned
  `{"success": true}`, the window stayed byte-identical, and no print dialog
  ever appeared. The leaf's `AXEnabled` is now checked before the press and a
  disabled item returns `isError` naming the item and the likely precondition.
  Because AppKit only runs `validateMenuItem:` when a menu is about to display,
  a disabled reading on the silent (menu-never-opens) path is treated as a
  suspicion rather than a verdict: the tool pays for the press-descend walk to
  get AppKit's fresh answer instead of refusing on stale state. This also
  subsumes the documented responder-chain caveat — Cut/Copy/Paste/Select All
  read as disabled in a non-key app, so those no-ops are now caught too.
- **`type_text` reads the write back instead of assuming it landed.** The
  keyboard fallback returned `{"success": true, "typed": "…"}` the moment the
  keystrokes were posted, whether or not any control received them. Observed on
  a web text field: success reported, the field's AX value absent afterwards.
  The result is now a three-state answer, because the two-state one had no
  honest place to put "I could not tell": `verified: true` means the text is
  observably in the field, an `isError` means it demonstrably is not (with the
  value the field actually holds), and `verified: false` plus a note means the
  element exposes no readable value so the caller must confirm another way.
  Whether the AX focus request was accepted is reported as `focused`, and a
  refused focus combined with an unreadable element is an error rather than a
  shrug — that pair is precisely "typed somewhere, no idea where".
- **`type_text` fires a search field's action after setting its value.**
  Setting `kAXValue` writes the string straight into the cell without running
  the text-did-change chain the control's target listens on. A plain text field
  does not care; a search field does everything through it. Font Book showed
  "mono" in the field while the list still read 362 typefaces, and a follow-up
  `send_shortcut return` did not help either because AX-set never made the field
  first responder. Search fields are now focused and confirmed after the set.
  Deliberately scoped to `AXSearchField`: `AXConfirm` on an arbitrary text field
  sends its action too, which for a form field can mean submitting the form.
- **`list_windows` no longer reports zero windows for an app that has them.**
  macOS excludes windows on an **inactive Space** from an app element's
  `kAXWindows` *and* from its `kAXChildren`. With one app fullscreen, every
  other app's windows vanish from accessibility at once: Safari, TextEdit,
  Preview, Xcode and QuickTime all reported zero while the window server listed
  their real ones. This is a system behaviour, not an AgentController one — the
  same answer comes back from any process holding the accessibility permission.
  Enumeration now falls through three tiers (`kAXWindows`, then
  `kAXFocusedWindow`, then `CGWindowListCopyWindowInfo`), labels each entry with
  its `source`, and explains the situation in a `note`. Only tier-one entries
  carry an `index`, and that is enforced by the type rather than by convention:
  the index lives inside the `accessibility` case, so a recovered window cannot
  be given one that would address a different window.
- **`snapshot` / `describe_screen` no longer pass a menu bar off as screen
  content.** When an app exposes no window the walk falls back to the
  application element, whose only child is the menu bar. Preview returned 362
  elements this way — every one an `AXMenuItem`, no window content, and nothing
  in the response saying so. The walked `root` is now part of the result, and
  the degraded `application` root carries a warning.
- **`screenshot_window` explains a capture failure instead of forwarding
  ScreenCaptureKit's wording.** Some apps release their window's backing
  surface while it is off-screen; Safari does it reliably. SCKit calls that
  "Failed to start stream due to audio/video capture failure", which reads like
  a permissions problem and is not one — `check_permissions` still reports
  screen recording and `screenshot_screen` still works, which sends anyone
  debugging it in the wrong direction. The error now names the cause and the
  workarounds. **No fallback was added, on purpose:**
  `SCContentFilter(display:including:)` does return an image for such a window,
  and that image is blank — wiring it in would have replaced an honest error
  with a screenshot that passes every automated check and shows nothing.
  `CGWindowListCreateImage` is unavailable from the macOS 15 SDK onward.
- **A `list_windows` call naming an app that is not running no longer lists
  every window on the system.** An unresolvable name fell through to `pid: nil`,
  which is the "list everything" path — so a typo'd bundle ID answered a
  different question than the one asked, plausibly enough to be believed.

## [2.5.0] - 2026-08-16

### Changed
- **The MCP bridge dispatches requests concurrently instead of one at a time.**
  The `while read line; curl; echo` loop held exactly one request in flight,
  which discarded the HTTP server's per-connection concurrency and made driving
  N apps cost N × the wall clock. Six requests across two apps: 19.7s before,
  4.4s after, byte-identical responses. Out-of-order replies are safe — every
  JSON-RPC response carries its request's id, so ordered responses were never
  required; the old ordering was an artifact of blocking curl. Concurrency is
  capped (`AGENTCONTROLLER_MAX_INFLIGHT`, default 8) as a safety rail, and
  stdout writes are serialized through a lock because PIPE_BUF is 512 bytes on
  macOS and a screenshot response is hundreds of KB. Still bash 3.2, still no
  new dependencies.
- **AX work is serialized per app rather than globally.** One process-wide
  `AXExecutor` actor meant every tool call queued behind every other one, even
  for disjoint apps. Two holds made that expensive rather than theoretical:
  `snapshot` holds its lane for an entire tree walk (72s observed on a large
  app) and `InputSimulator.typeText` holds it with a per-character `usleep` —
  either one froze every other app. Each app now gets its own serial lane;
  ordering within an app is unchanged. Operations that drive system-wide HID
  (the `foreground: true` paths that move the real cursor and change the
  frontmost app) still share one global lane, because they contend for one
  cursor. Background PID-targeted work is deliberately *not* excluded from
  foreground work: it touches neither the cursor nor the frontmost app, so
  there is no shared resource between them.
- **Server instructions and the `run_steps` / `click` descriptions now steer
  toward batching and element ids.** The instructions prescribed a
  one-tool-call-per-action loop and never mentioned `run_steps`; a real
  three-day session followed them exactly — 1,892 calls, every one alone
  in its own model turn, `run_steps` used zero times. At ~0.3s of server time
  per call, that run spent nearly all its wall clock waiting on the model. The
  instructions now prescribe snapshot-once-then-`run_steps`, note that steps
  naming different apps batch together, and state why `elementId` beats a
  selector (O(1) resolve vs a tree walk that retries until timeout on a miss;
  measured p90 0.47s at 94% success versus 5.29s at 84%).
- The server instructions and the Focus Guard denial message now state the
  no-focus-steal rule as channel-independent: it protects the outcome, not
  just this server's tools, and explicitly names the shell/AppleScript bypass
  (`osascript` `activate`/`set frontmost`, System Events `keystroke`/`click
  at`, `open` without `-g`) as equally forbidden — with "stop and ask the
  user" as the sanctioned move when no background-safe path exists. A guard
  worded as a tool behavior taught a driving model to switch tools; naming
  the invariant closes the letter-vs-spirit gap.
- **Relicensed from "personal use only, all rights reserved" to Apache-2.0**,
  in preparation for making the repository public. The `iOS/` subtree keeps its
  upstream MIT license, which is retained as required and remains in force for
  that code.

### Added
- **`AXElementSearch.findProbing`** — reports what a walk saw (`nodesVisited`,
  `nearMisses`, `oneAway`, `criteriaCount`) alongside its matches, at no extra
  cost: the counters come from the per-node attribute snapshot the match
  already reads. This exists to tell "the control has not rendered yet" apart
  from "this selector describes nothing in this app". Both produce zero
  results, but the first is worth waiting out and the second is a 4-second
  wait for an answer that cannot change — 111 of 824 clicks in one measured
  session, 14.4 minutes. `InteractionTools.searchIsHopeless` consumes it: when
  the first walk saw a substantial rendered UI (≥50 nodes) and no element was
  one criterion away from matching, the retry deadline collapses to one grace
  retry (0.45s) instead of the full timeout. A control that renders a frame
  late still self-heals inside the grace window; a selector that describes
  nothing stops costing 4 seconds. Elements one-away keep the full timeout —
  a wrong "hopeless" costs the agent a recovery turn, a wrong "keep waiting"
  costs 4 seconds, and the rule is biased accordingly. Unit-tested headless
  (`SearchProbeTests`).
- **FocusWatcher** — Focus Guard now guards the outcome, not just this
  server's tools. While the guard is on, if an app this server has driven
  becomes frontmost within 30 seconds of tool activity (something the
  dispatcher itself refuses to do, so the activation came from outside — a
  shell `osascript` bypass, `open` without `-g`, or the app itself), the
  user's previous app is re-activated and a warning rides the next tool
  result so the driving agent self-corrects in-band. Deliberate user clicks
  are out of scope by construction: only driven apps count, and only during
  active tool traffic. The attribution rule is a pure function with a
  headless truth-table test.
- `launch_app` takes an optional `paths` array: files/folders open in the app
  at launch (`open -g -a App <path>` semantics), background-safe, and it works
  when the app is already running. This removes the one workflow that used to
  force a focus steal — feeding a document to the app's open panel with
  synthesized ⌘⇧G keystrokes, which only land in the frontmost app. Observed
  in the wild: an agent bypassed Focus Guard with shell `osascript` activation
  solely to do exactly that.
- `NOTICE` file recording prior art and attribution: Maestro (mobile.dev,
  Apache-2.0) for the tolerant interaction model and the flow concept — design
  influence only, no Maestro source is included — and blitzdotdev/iPhone-mcp
  (MIT) as the origin of the iOS backend, with the modifications made since.
  Apache-2.0 section 4(d) requires redistributors to carry this forward.
- README "Credits and prior art" section stating what was inherited, what was
  hardened, and what is original (both desktop backends and the unified
  cross-platform tool contract).

### Internal
- Legacy `~/.blitz-iphone-mcp` / `~/.blitz` runtime roots and the external
  gesture-viewer socket name are now isolated behind named `LEGACY_*` constants
  rather than appearing as inline literals. Resolution order and behavior are
  unchanged — these paths are load-bearing for existing installs and are
  deliberately not renamed.

## [2.4.2] - 2026-07-30

### Fixed
- `dismiss_keyboard` failed on keyboards without a toolbar Done button (a
  search keyboard has only its return key): WDA is now given the standard
  return-key labels (done/return/search/go/send/...) it may tap to close
  the keyboard. Verified against the iOS 18 Settings search keyboard on a
  physical iPhone; the corrected keyboard flow passes 11/11.

## [2.4.1] - 2026-07-30

Full-surface verification on a physical iPhone 11 Pro Max (55/57 checks;
the two failures were suite assumptions about the iOS 18 Settings layout,
not tool defects).

### Fixed
- `device_action` with a numeric HID keycode on a physical device claimed
  success while doing nothing (WebDriverAgent has no keycode support). It
  now returns an honest error telling the caller to pass a character
  string; `key-sequence` of only keycodes does the same.

## [2.4.0] - 2026-07-30

The iOS backend drops Python from every hot path: simulator input and
describe operations now speak gRPC directly to `idb_companion`, the native
daemon the Python `idb` CLI itself talks to. The backend runs fully on a
machine with no working Python; the venv-based CLI survives only as an
automatic fallback.

### Added
- Direct gRPC companion transport (`companion-client.ts`), with the
  `idb.proto` service definition vendored unmodified from facebook/idb (MIT).
  Runtime deps: `@grpc/grpc-js` + `@grpc/proto-loader` (both pure JS).
- HID event construction ported from fb-idb to TypeScript: taps, swipes,
  buttons, keycodes, and the full ASCII keymap including shifted symbols.
- `key-sequence` accepts mixed characters and keycodes on the companion path
  (the Python CLI path only took keycodes).

### Changed
- Transport order for simulator input and describes: companion gRPC → warm
  Python shell → one-shot `idb`, falling back per call. A companion that
  fails to start enters a 60s cooldown so every subsequent call degrades to
  the fallback instantly instead of re-paying the startup timeout.
- The companion is spawned with `--only simulator` (it otherwise pair-probes
  every USB-connected iPhone at startup) and `--log-level info`, and its
  stderr is consumed without being mirrored into the server log (the default
  debug level dumps entire accessibility payloads per query).

### Fixed
- The companion's gRPC server binds IPv6 `[::]` and ACCEPTS IPv4-mapped
  connections without ever serving HTTP/2 on them, so connecting to
  `localhost`/127.0.0.1 produced calls that hang until deadline. The client
  now connects to the `[::1]` literal first, with 127.0.0.1 kept only for a
  v4-only companion build (where the v6 attempt fails fast instead).
- The companion's accessibility attach is flaky: an instance that attaches at
  a bad moment serves a single zero-frame stub element forever while a fresh
  attach sees the full tree. Every attach is now validated with a probe and
  respawned once before the transport gives up and falls back.

## [2.3.0] - 2026-07-30

A deep performance pass on the iOS backend: the agent-facing hot paths now
answer in tens of milliseconds instead of seconds, and every input command is
honestly acknowledged instead of fired blind.

### Changed
- The persistent `idb` shell is now a framed request/response channel (every
  command is terminated by idb's `SUCCESS=` sentinel). Taps, swipes, buttons,
  and text input resolve when the simulator actually executed them (~2ms
  acked) instead of returning before the gesture ran.
- `describe-all`/`describe-point` ride the warm shell instead of booting a
  Python interpreter per call: `describe_screen` drops from ~185ms to ~45-70ms.
  The one-shot invocation remains as an automatic fallback.
- `tap_element` and `wait_for_element` try a describe-all fast path before the
  grid scan on simulators: a hit costs ~40-90ms instead of 1.2-2.6s. The grid
  scan still runs whenever the fast path finds nothing (every third poll and
  the final one for `wait_for_element`), so recall is unchanged.
- `wait_for_element` polls adaptively (250ms growing to 1s) instead of a fixed
  500ms when no `intervalMs` is given.
- The server prewarms the simulator transports (idb shell, companion
  connection, ax-scan daemon, screen size) in the background right after the
  MCP transport connects, and again after `boot_simulator` — the first tool
  call no longer pays the ~2-3s of cold starts.
- Element output from `describe_screen`, `scan_ui`, `tap_element`,
  `wait_for_element`, and `describe_after` is a compact normalized shape
  (label/value/title/id deduplicated, integer frames, no always-null or
  duplicate fields): payloads shrink ~60-65%, identical information content.
- Simulator screen size is measured from the AX tree's root element (exact
  for any model and orientation) instead of a hardcoded per-model table that
  mis-sized unknown models like iPhone Air; the table survives only as a
  fallback, extended and no longer queried through a shell.

### Fixed
- The idb shell's stdout was piped but never consumed, so ~650 commands in
  one session would fill the pipe buffer and wedge the shell silently.
- Writing to a dead idb shell's stdin could raise an unhandled EPIPE stream
  error and crash the whole server.
- Concurrent shell starts (a tool call racing the prewarm) could spawn two
  `idb shell` processes; startup is now deduplicated in-flight.
- Parallel WDA calls needing a session (`get_device_info` fans out four)
  raced `POST /session` and leaked sessions; creation is now deduplicated.
- `terminate_app` on an app that is not running now succeeds (the desired
  state already holds) instead of surfacing a raw simctl exit-3 error.
- A timed-out shell command now restarts the shell instead of leaving the
  response framing permanently misaligned.

## [2.2.0] - 2026-07-30

The iOS backend grows from 21 to 36 tools and gets a second performance pass.

### Added
- Fifteen new iOS tools: `tap_element` (find-by-text + tap in one call),
  `read_alert`, `handle_alert`, `dismiss_keyboard`, `lock_screen`,
  `unlock_screen`, `get_device_info` (battery, thermal, lock state, active
  app), `send_push`, `set_location`, `set_permission`, `set_appearance`,
  `set_status_bar`, `set_content_size` (Dynamic Type), `boot_simulator`,
  `shutdown_simulator`. Simulator-only
  and device-only tools return honest unsupported errors on the other target.
- `VOLUME_UP`/`VOLUME_DOWN` buttons in `device_action` (physical devices).
- `list_devices` now lists shutdown simulators too, so an agent can pick one
  and boot it with `boot_simulator`.

### Changed
- Screenshot previews ship as downscaled JPEG instead of PNG, cutting the
  inline payload roughly 4x; the full-resolution PNG path is still returned.
- Physical-device screenshots use WebDriverAgent's session-less root endpoint,
  removing a session round-trip and a stale-session failure mode.
- Every `simctl` invocation now carries a timeout so a wedged CoreSimulator
  surfaces as a tool error instead of a hung call, and booted-udid resolution
  no longer goes through a shell.

### Fixed
- `set_orientation` invalidates the cached screen frame, so coordinate
  filtering is correct after rotating the device.

## [2.1.0] - 2026-07-30

AgentController gains an iOS backend: one MCP family now drives macOS,
Windows, and iOS (simulators and physical iPhones).

### Added
- iOS backend (`iOS/`, TypeScript/Node, MCP stdio) derived from
  blitzdotdev/iPhone-mcp (MIT, notice retained), driving simulators via
  `idb`/`simctl` plus a native accessibility scanner, and physical iPhones via
  WebDriverAgent.
- Eleven new iOS tools beyond the upstream ten: `open_url`, `terminate_app`,
  `install_app`, `uninstall_app`, `get_clipboard`, `set_clipboard`,
  `wait_for_element`, `get_orientation`, `set_orientation`,
  `start_recording`, `stop_recording` — plus a `double-tap` gesture.
  Simulator-only and device-only tools return honest unsupported errors on
  the other target.
- MCP `readOnly`/`destructive`/`openWorld` annotations on all 21 iOS tools,
  and `serverInfo` sourced from package.json instead of a hardcoded string.
- CI job typechecking and building the iOS backend; the tool-contract guard
  now also verifies the iOS registry against its documentation.

### Fixed
- The iOS live-screen viewer listened on all interfaces, exposing an
  unauthenticated device screen stream to the local network; it now binds
  loopback only.
- iOS child processes interpolated caller-supplied identifiers into shell
  strings; they now use argument arrays.

### Changed
- iOS tool output is compact JSON, device discovery and UI reads run
  concurrently, screenshots derive dimensions from the PNG header instead of
  a second `sips` exec, and WebDriverAgent requests carry deadlines (3s for
  reachability probes) so a wedged WDA cannot hang tool calls.

## [2.0.0] - 2026-07-30

AgentController becomes a cross-platform desktop automation project with one MCP
contract across native macOS and Windows backends.

### Added
- Native Windows 10/11 server built with .NET 9, Windows UI Automation, and
  Win32 APIs, including stable element handles, assertions, screenshots,
  flows, window control, menus, clipboard, and background UIA interactions.
- Foreground-gated Windows implementations for `double_click`, `right_click`,
  `send_shortcut`, `swipe`, and `drag_drop`. Each requires `foreground:true`,
  verifies foreground acquisition, and restores the previous focus and cursor.
- Self-contained Windows publishing, protocol smoke coverage, a disposable UI
  fixture, and end-to-end integration checks for all five raw-input tools.
- A new cross-platform application icon for the macOS bundle, Windows
  executable, and repository identity.

### Changed
- Renamed the application, packages, namespaces, binaries, bundle identifier,
  MCP server names, scripts, runtime directories, documentation, and CI paths
  to the AgentController identity.
- Versioned both native backends together at 2.0.0.
- The repository documentation now leads with the shared platform contract and
  calls out capability and security differences explicitly.

### Compatibility
- Both backends register all forty-nine tool names (the desktop contract at that release). Windows implements forty-six natively and
  returns truthful unsupported errors for app-state reset and video recording.
- Existing installations and runtime data are not deleted during migration;
  v2 uses new application IDs and directories and must be registered once.

## [1.5.0] - 2026-07-17

The reliability release, from a three-agent deep review of the whole stack.
Closes the full hang chain (hung target app → hung server → wedged bridge →
dead session) and a process-killing crash, and modernizes the MCP surface.

### Fixed
- **Server crash on spec-legal input**: `tools/call` without the optional
  `arguments` key hit handler force-unwraps and killed the process. Absent
  arguments now normalize to `{}` at both dispatch choke points.
- **Hang chain**: a process-wide AX messaging-timeout floor (system-wide
  element) bounds every AX call — previously only app roots were bounded and
  each child ref ran at the ~6s system default; the bridge adds
  `--max-time 180` with a distinct deadline-vs-refused message.
- **Bridge correctness**: error replies now echo the request's own id
  (id:null errors were uncorrelatable, so clients waited out their own
  timeout instead of seeing the message), notifications never get replies,
  bodies stream via `--data-binary @-` (ARG_MAX-proof), and non-200 responses
  are wrapped as proper JSON-RPC errors.
- **DMG-install first run**: the app now bundles the canonical bridge script
  (Contents/Resources) and installs/refreshes `~/.agentcontroller/` from it. The
  old embedded bootstrap sent no bearer token — DMG installs (which never run
  build.sh) got a 401 on every request.
- **run_steps**: a step whose handler throws is recorded as a failed step;
  previously it aborted the loop and discarded every accumulated result.
- **Stale element handles**: cached `elementId` refs are liveness-probed; a
  dead handle with no fallback selectors fails fast with a re-snapshot hint
  instead of polling a search that can never match for the full timeout.
- **double_click false success**: a refused press on an element with no
  geometry was reported as success; it now returns a recovery-path error.
- **type_text**: `value`/`index`/`nth` now count as targeting selectors
  (previously text went to whatever held focus).
- **Selector depth parity**: searches default to depth 12 matching
  `snapshot`, so snapshot-visible elements are reachable by selector tools.
- `--skip-notarize` DMGs are now actually codesigned (the summary already
  said "signed").

### Added
- **MCP tool annotations**: `readOnlyHint` on the 23 pure-read tools,
  `destructiveHint` on `reset_app_state`/`quit_app`/`set_clipboard`,
  `openWorldHint:false` everywhere — clients can gate approvals sensibly.
- **protocolVersion negotiation**: only supported revisions are echoed
  (2024-11-05 / 2025-03-26 / 2025-06-18).

### Changed
- Tool JSON payloads are compact (no pretty-printing) — removes a 10-30%
  whitespace token tax on every tree/snapshot/list response.

## [1.4.0] - 2026-07-17

The Focus Guard release: "background by default" is now a guarantee, not a
convention. A driving agent was observed calling `activate_app` before a
screenshot that never needed it — yanking the user to the tested app mid-run.
Tool descriptions alone are hints; the dispatcher now enforces them.

### Added
- **Focus Guard** (default ON; toggle in the menu-bar dropdown and the status
  window; persisted across launches): the tool dispatcher refuses
  `activate_app` and any `foreground:true` escalation with an instructive
  error that re-steers the agent onto the background-safe path instead of
  executing the call. The single dispatch-level gate also covers steps
  replayed through `run_steps` / `run_saved_flow`.
- Server `instructions` (MCP `initialize`) now lead with the golden rule:
  never `activate_app`, never `foreground:true` — screenshots capture
  background and hidden windows, so the app never needs to be frontmost.

### Changed
- `activate_app` tool description now leads with the focus-steal warning and
  documents the Focus Guard refusal.

## [1.3.2] - 2026-06-18

Permission-UX fixes uncovered while moving to the notarized Developer ID build:
switching the signing identity reset TCC, and two gaps made re-granting and
re-opening the app more confusing than it should be.

### Fixed
- **Screen Recording "Enable" button** now calls `PermissionChecker.requestScreenRecording()`
  before deep-linking to System Settings. Previously it only opened the Settings
  pane — but macOS doesn't list an app under Screen Recording until it actually
  *requests* capture, so the pane showed a list the app wasn't in yet. (Mirrors
  the Accessibility row, which already did this.)
- **Re-opening a running AgentController** from Spotlight / Finder / Launchpad now
  resurfaces the main window via `applicationShouldHandleReopen`. As an
  `LSUIElement` (no Dock icon), a re-launch previously looked like a no-op.

## [1.3.1] - 2026-06-17

Distribution-signing release: builds are now signed with the personal
**Developer ID Application** identity (Team `U4VYZ8CUN9`) and notarized by
Apple, so the app and its DMG open with no Gatekeeper warning on any Mac —
not just the build machine. The same Team ID is retained, so Accessibility /
Screen-Recording grants persist (a one-time re-grant may be needed the first
launch after switching from the old Apple Development signature).

### Changed
- Signing identity moved from `Apple Development` (development-only; rejected by
  Gatekeeper) to `Developer ID Application` + notarization (the only combination
  Gatekeeper accepts for distribution outside the App Store).

## [1.3.0] - 2026-06-12

The "fully invisible QA" release: a complete test run — launch, interact,
assert, screenshot, record — now happens without the user ever losing focus,
their cursor, or even seeing the app under test.

### Added
- `hide_app` / `unhide_app` — invisible mode. Interactions **and** screenshots
  keep working while the app is hidden (ScreenCaptureKit renders hidden windows
  fresh; verified live). State-verified, since `NSRunningApplication.hide()`
  misreports success right after launch.
- `start_recording` / `stop_recording` — H.264 `.mov` window recording via
  `SCRecordingOutput` (macOS 15+), for visual evidence of a QA flow.
- `get_focused_element` — report the app's internal keyboard focus; works on
  background and hidden apps.
- `get_clipboard` / `set_clipboard` — verify copy/export flows (descriptions
  warn that the clipboard is system-wide shared state).
- `windowIndex` parameter and precise minimized-window errors on
  `screenshot_window`.
- Off-target warnings on coordinate input: PID-targeted events outside every
  window of the target app are silently dropped by macOS — the tools now say so
  instead of reporting a clean success.
- `scope` parameter on `assert_*`, `read_text`, `read_all_text`,
  `find_elements`, and `wait_for_element` for parity with interaction tools.

### Changed
- `launch_app` and `open_url` no longer activate their target (the last two
  focus-stealing tools); `foreground: true` restores the old behavior.
- All interaction tools run background-first: AX actions / `CGEvent.postToPid`
  per-process delivery, never the global HID stream, never a cursor warp
  (groundwork landed 2026-06-02, completed in this release).
- `navigate_menu` resolves the menu hierarchy by *reading* the AX tree and
  presses only the leaf — no menu ever opens on screen; press-descend remains
  as an automatic fallback for lazily-populated menus.
- `screenshot_window` picks the most plausible main window (layer 0, on-screen,
  largest) instead of enumeration-order-first, which could be a tooltip or
  status-item panel.
- Element handles are now tracked per app, so interleaved two-app testing no
  longer invalidates the other app's `e1, e2, …` ids.
- `type_text` retries the AX value readback once before falling back to
  keystrokes (SwiftUI applies AX sets asynchronously).

### Fixed
- CI workflow targeted a nonexistent `main` branch and an SDK too old to
  compile the recorder; now runs on `master` with the macOS 15 toolchain.

## [1.2.0] - 2026-06-01

Turned AgentController from an automation toy into a QA harness, and hardened the
transport. Includes everything shipped since 1.0.0 (April performance and
TCC-persistence work).

### Added
- Assertions: `assert_visible`, `assert_not_visible`, `assert_value` — poll
  until satisfied; failures return MCP `isError` so pass/fail is unambiguous.
- `snapshot` / `describe_screen` — compact element lists with stable handles
  (`e1, e2, …`) the interaction tools accept via `elementId`.
- Text extraction (`read_text`, `read_all_text`) and replayable flows
  (`run_steps`, `save_flow`, `list_flows`, `run_saved_flow`).
- `description` / `descriptionContains` / `labelContains` matchers; consistent
  selector vocabulary across all tools.
- Signed + notarized DMG packaging in `build.sh`.

### Changed
- 5× faster tree walks via batched AX attribute reads; AX messaging timeouts;
  `SCShareableContent` caching; serialized input through a dedicated executor.

### Security
- Per-launch 256-bit bearer token (constant-time compare), IPv4-loopback-pinned
  listener, Origin/Host rejection against DNS rebinding, body size caps, and
  read deadlines on the bespoke HTTP server.

## [1.0.0] - 2026-03-27

### Added
- Initial release: native macOS app automation over MCP — menu-bar app, bespoke
  HTTP + JSON-RPC server, stdio bridge for Claude Code, Accessibility-API
  inspection and interaction, screenshots, window and menu tools.
- Developer ID signing + hardened runtime so TCC grants persist across
  rebuilds.
