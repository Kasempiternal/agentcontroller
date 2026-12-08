# ADR-001: AgentController v4.0.0 Contract, Module Architecture, and Entropy Governance

- **Status:** Accepted (Stage 0 foundation for `refactor/v4-entropy-overhaul`)
- **Date:** 2026-12-07
- **Supersedes:** Implicit v3.x tool conventions and grep-based contract checks
- **Evidence Base:** Full codebase audit + empirical telemetry across 4,233 agent sessions (11,541 MCP calls, 1,070 failures, 41 retry storms)

---

## 1. Context

AgentController v3.3.1 spans four unshared platform implementations (macOS Swift, iOS TypeScript/ObjC, Windows C#/.NET, Linux Python) totaling ~48k LOC. Empirical telemetry from 11,541 real-world agent calls and static architectural review surfaced four root sources of entropy:

1. **Broken module DAG and duplicate primitives on macOS:** `AccessibilityEngine` depended on `MCPServer` solely for `JSONValue`; `ScreenCapture` declared a phantom dependency on `AccessibilityEngine`; four separate `NSLock` + `CheckedContinuation` boxes and three separate `JSONSerialization` converters coexisted; three separate stdio-to-HTTP bridges coexisted (`CLICore/MCPBridge.swift`, `Scripts/agentcontroller-mcp-bridge.sh`, and an inline serial bash fallback in `SetupManager.swift`).
2. **4-hop split-brain routing in `MCPTools`:** Tool dispatch crossed `ToolRegistry`, `WebKitRouter`, `BrowserRouting` (smuggling private `_pageURL`/`_cdpPort` keys), `BackendRouter` (bouncing `.webkit` back to `WebKitRouter`), and inline `SafariWindows` calls across six tool files. `WebCDPBackend` and `WebKitRouter` duplicated selectors, polling loops, DOM scripts, and consent checks while drifting in behavior (`run_app_code`, `read_all_text`, `navigatingTools`, `scroll`, and WebKit `click` self-contradicting error).
3. **Cross-platform schema drift invisible to CI:** `Scripts/check-tool-contract.sh` checked only tool names and the first 60 characters of single-line descriptions, allowing 16+ parameter/type/return-shape divergences across macOS, Windows, Linux, and `docs/TOOLS.md` (`timeout` seconds vs `timeoutMs`, `assert_value` `equals`/`contains` vs `expected`, `scroll` args, `read_all_text` shapes).
4. **High-friction agent UX traps verified in session logs:** Web `click`/`type_text` rejected selectors (the #1 `run_steps` killer); WebKit `run_app_code` swallowed JS exception messages/stacks (41x) and rejected `return`/top-level `await` (18x) while returning unbounded outputs (30x); `pid` parameters failed or were silently ignored (78x in Antigravity); agents escaped to headless Chrome `--screenshot` (69x) for full-page captures and `file://` HTML renders, and to Safari AppleScript (66x) to list/close authenticated tabs.

Breaking v4.0.0 changes are approved to converge on a single Day-1 canonical design with zero legacy shims.

---

## 2. Canonical v4.0.0 Desktop Tool Contract (`contracts/desktop-tools.json`)

`contracts/desktop-tools.json` is the **single machine-readable source of truth** for the desktop MCP surface. `docs/TOOLS.md` is generated from it, and Swift, Linux, Windows, and CI contract checks validate strictly against it.

### 2.1 Tool Surface Changes (`52` Desktop Tools Total)

- **Removed (2 duplicate aliases):**
  - `describe_screen`: redundant alias of `snapshot`. All desktop callers use `snapshot`.
  - `drag_drop`: redundant alias of `swipe`. All desktop callers use `swipe` (`startX`, `startY`, `endX`, `endY`, `duration`).
- **Added (2 authenticated browser tab tools):**
  - `list_tabs` (`readOnlyHint: true`): Lists open tabs for Safari, Chrome (attached CDP), or WebKit (`{backend, browser?, count, tabs: [{windowIndex, tabIndex, title, url, active, isAgentWindow?, profile?, page?}]}`). On Windows/Linux, returns an explicit unsupported error (unless attached CDP is explicitly added later).
  - `close_tab`: Closes a tab matching `tabIndex` (with optional `windowIndex`), `urlContains`, or WebKit `profile`/`page`. Explicit unsupported error on Windows/Linux.
- **Total count:** **52 desktop tools** across all three desktop backends:
  - macOS: **52 native** (0 unsupported)
  - Windows: **47 native, 5 explicit unsupported** (`reset_app_state`, `start_recording`, `stop_recording`, `list_tabs`, `close_tab`)
  - Linux: **47 native, 5 explicit unsupported** (`reset_app_state`, `start_recording`, `stop_recording`, `list_tabs`, `close_tab`)
  - Read-only (`readOnlyHint: true`): **24 tools** (`list_tabs` replaces `describe_screen`).
  - Destructive (`destructiveHint: true`): **3 tools** (`quit_app`, `reset_app_state`, `set_clipboard`).
  - iOS server (`iOS/`): keeps its dedicated phone-native **36-tool** surface, decomposed into domain modules and verified by a Node unit test suite.

### 2.2 Unified Cross-Platform Parameter & Return Semantics

1. **Target identification (`app`, `pid`, `elementId`, `url`, `browser`, `udid`, `target`):**
   - Every app-targeting tool accepts `pid` (integer) as a first-class alias for `app` (string), and `app` also accepts decimal PID strings, bundle IDs, app names, URLs, or simulator UDIDs.
   - `app` is **not** marked `required` in JSON Schema whenever `pid`, `elementId`, `url`, `browser`, `udid`, or `target` can identify the target. Runtime resolution validates target presence and auto-resolves `app`/`pid` from `HandleRegistry` when `elementId` is supplied (while validating `expectedPID` if both `app`/`pid` and `elementId` are supplied).
2. **Timeouts in seconds everywhere:**
   - `timeout` (`number`, seconds) is the sole timeout parameter across macOS, Windows, and Linux. `timeoutMs` is retired.
3. **WebKit & CDP parity on interactions and queries:**
   - `click`, `double_click`, `type_text`, `read_text`, and `screenshot_element` accept `elementId`, standard selectors (`role`, `title`, `titleContains`, `identifier`, `value`, `description`, `descriptionContains`, `labelContains`, `index`), OR coordinates (`x`, `y` for clicks) directly on WebKit and CDP without requiring a prior `snapshot` round-trip.
   - `assert_not_visible` and timed-out `assert_visible`/`wait_for_element` perform **non-mutating** DOM checks on WebKit so live `elementId`s remain valid.
   - `navigatingTools` is one shared constant across WebKit, CDP, and Safari: `["snapshot", "read_all_text", "screenshot_window", "find_elements", "assert_visible", "assert_not_visible", "assert_value", "wait_for_element"]`.
4. **Unified tool schemas & return shapes:**
   - `assert_value`: `{equals, contains, enabled, focused, checked, timeout, scope}` across macOS, Windows, and Linux (retiring Windows/Linux's divergent `expected`).
   - `read_all_text`: returns `{text, items, count, backend}` consistently across AX, WebKit, CDP, Windows, and Linux (`text` is the newline-joined string; `items` is the string array; `count` is `items.count`).
   - `scroll`: accepts floating-point `deltaX`/`deltaY` everywhere; `x`/`y` optional when targeting a web page or element selector (required only for coordinate-based AX scroll).
   - `screenshot_window` / `screenshot_element` / `screenshot_screen`: default `format: "jpeg"`, `maxLongestSide: 1280`, `quality: 0.75` (down from 1400/0.7 to cut context payload size); `screenshot_window` adds `fullPage: boolean` (WebKit & CDP full scrollable document capture); all three add `outputPath: string` (write image directly to disk and return `{path, width, height, bytes, format}` without inline base64).
   - `run_app_code`: removes dead `language` parameter; wraps JS execution in an async function body supporting both `return` and top-level `await` on WebKit and CDP; captures and returns full JS exception message + stack + line/column; returns unwrapped `result` consistently on both WebKit and CDP; enforces `maxOutputBytes` (default `32768`) with graceful truncation or `outputPath` file spill; scopes `CodeExecConsent` per origin (host+port) rather than globally across all sites.
   - `type_text`: honors `append: true` on AX fields (never clobbers existing text via `setValueViaAX` when `append` is true).
   - `set_window_bounds`: rejects partial single-axis calls (`x` without `y`, or `width` without `height`) with an actionable error instead of returning a silent no-op success.
   - `run_steps` / `run_saved_flow`: advertise `includeNestedMedia` on both tools; return `{ran, failedAt?, results}` across all three desktop backends; enforce strict total `replyBudgetChars` even across many small steps.

---

## 3. macOS Swift Module DAG & Ownership Rules

### 3.1 Target Dependency Graph

```
CoreJSON            (Foundation only; zero internal dependencies)
PortOwnership       (Darwin only; zero internal dependencies)
ScreenCapture       (ScreenCaptureKit/CoreGraphics/ImageIO; zero internal dependencies)
AccessibilityEngine -> CoreJSON
MCPServer           -> CoreJSON  (re-exports CoreJSON publicly)
CLICore             -> CoreJSON, PortOwnership
CLI                 -> CLICore
MCPTools            -> CoreJSON, AccessibilityEngine, ScreenCapture, MCPServer, PortOwnership
AppCore (Wave 1+)   -> CoreJSON, MCPServer, AccessibilityEngine, ScreenCapture, MCPTools
App                 -> AppCore (minimal @main entry point)
AgentControllerTests -> CoreJSON, MCPServer, AccessibilityEngine, MCPTools, ScreenCapture, CLICore, PortOwnership (+ AppCore once split by @swift-core)
```

Enforced invariants (checked by `Scripts/arch-guardrails.sh` in CI):
- `AccessibilityEngine` MUST NOT depend on or import `MCPServer`.
- `ScreenCapture` MUST NOT depend on or import `AccessibilityEngine` or `MCPServer`.
- `CoreJSON` MUST NOT depend on any internal target.
- `JSONValue.init(foundationObject:)` in `CoreJSON` is the sole Foundation-to-`JSONValue` converter (all 3 legacy converters deleted).

### 3.2 Consolidated Core Infrastructure (`@swift-core`)

1. **Single canonical bridge (retire bash bridges):**
   - `CLICore/MCPBridge.swift` (`~/.agentcontroller/bin/agentcontroller mcp`) is the sole stdio-to-HTTP bridge.
   - `Scripts/agentcontroller-mcp-bridge.sh` (317L) and the inline bash fallback in `SetupManager.swift` are deleted.
2. **Atomic endpoint publication (`~/.agentcontroller/mcp-endpoint.json`):**
   - Single `0600` JSON file `{ "port": UInt16, "token": String, "pid": pid_t }` written atomically via temp file + `Darwin.rename`, replacing the non-atomic `mcp-port` + `mcp-token` pair.
   - `SetupManager` owns directory/endpoint/bundle staging via a single `AgentControllerPaths` definition shared with `CLICore` (no swallowed `try?` failures; no in-place file overwrites).
3. **Unified `LoopbackClient` + `OnceLatch<T>`:**
   - `CLICore` shares one `LoopbackClient` (`URLSessionConfiguration.ephemeral`, proxy bypass, `Bearer` auth, `PortOwnership` peer verification closing the TOCTOU window, single bounded startup wait eliminating the 30s+25s double hang).
   - One generic `OnceLatch<T>` replaces `HTTPServer.ContinuationBox`, `WindowManager.ResumeOnce`, `WindowRecorder.FinishSignal`, and `BoundedDispatcher.makeDone`.
4. **Hardened `HTTPServer` & runtime safety:**
   - Strictly validate HTTP method (`POST`), path (`/mcp`), UTF-8 headers, single valid integer `Content-Length`, reject `Transfer-Encoding: chunked`, reject premature EOF, JSON-encode all error bodies, notify `AppDelegate`/`AppState` on permanent listener failure, and properly classify JSON-RPC `"id": null` as a request rather than a notification.
   - Prune dead PIDs in `FocusWatcher`; honor `Task.isCancelled` in `InputSimulator` background loops; unify `WindowCapturer` capture paths; align `RecordingShutdown` timeout (>= `finalizeTimeout`).
   - Split testable `AppCore` library from `App` `@main` executable and add unit tests for `AppState`, `SetupManager`, and CLI subcommands.

### 3.3 Unified Routing, Handle Registry & Web Driver (`@swift-tools`)

1. **Collapse 4-hop routing into `TargetResolver`:**
   - Replace `WebKitTarget.parse` + `BrowserRouting.prepare` + hidden `_pageURL`/`_cdpPort` smuggling + `BackendRouter.dispatch` + inline `SafariWindows` overrides with a single `TargetResolver.resolve(tool:arguments:)` returning a typed `ResolvedEndpoint`:
     - `.webkit(WebKitTarget)`
     - `.cdp(CDPTarget)` (unifying `AttachedChrome` + `ChromeLauncher` so `"chrome"` never attaches to Edge/Brave)
     - `.safari(SafariTarget)` (authenticated Safari window/tab management + AX fallback)
     - `.blender(BlenderEndpoint)`
     - `.iosSim(udid: String)`
     - `.ax(pid: pid_t)`
2. **Unified `HandleRegistry`:**
   - Merge `ElementHandleStore` and `RoutedHandleStore` into a single actor storing typed handles (`ax`, `webkit`, `cdp`, `blender`, `iosSim`) with uniform scope/PID verification, uniform stale-handle errors, and automatic scope eviction when a WebKit page or CDP session closes.
3. **Shared `WebPageDriver` + JS DOM Library + `Polling.until`:**
   - Share `WebSelector`, `Polling.until`, `assert_*`/`wait_for_element`/`find_elements` response builders, and DOM interaction/query/eval JS scripts across `WebKitBackend` and `WebCDPBackend`.
   - Fix `WebKitPage.waitForLoad` generation token, `WebKitBackend` reaper lifecycle, `WebCDPBackend` eviction/tab-leak/zombie-Chromium/cancellation bugs, and `InteractionTools` 5x duplicated target-resolution blocks.

---

## 4. iOS Backend, Cross-Platform Parity & Governance

- **`iOS/` (`@ios-backend`):** Decompose `mcp-server.ts` (1,789L) into domain modules; eliminate 16 `WDAClient` casts; secure `viewer/server.ts` (`Origin`/`Host` + `URIError` + socket/interval lifecycle); fix `device-discovery.ts` `localhost:8100` cache poisoning and `wda-client.ts` `describePoint`; serialize `ax-scan-client.ts` with clean `READY\n` framing and harden `ax-scan.m`; route all simulator tools through `resolveActionUdid` and clean `get_screenshot` temp files; ship a real `node --test` unit test suite.
- **`Linux/`, `Windows/`, `Integrations/`, `Scripts/`, CI (`@cross-platform`):**
  - Sync `Linux/` and `Windows/` registries, handlers, tests, and smoke scripts strictly to `contracts/desktop-tools.json` (47 native + 5 explicit unsupported; fix `CapabilityRecord.handles` per-backend guards).
  - Harden `Integrations/claude/hooks/focus-guard.py` (close all 6 identified bypasses) and add Antigravity integration parity under `Integrations/antigravity/`.
  - Promote the empirical telemetry miner to `Scripts/audit-sessions.py`.
  - Upgrade `Scripts/check-tool-contract.sh` to validate full JSON schemas/annotations against `contracts/desktop-tools.json`, add a `docs/TOOLS.md` generator, add `Scripts/arch-guardrails.sh`, and update `build.sh` (`-warnings-as-errors`, no bash bridge) and `.github/workflows/ci.yml`.

---

## 5. Consequences

- **Breaking changes in v4.0.0:** `describe_screen` and `drag_drop` are removed; `timeoutMs` and `assert_value.expected` on Windows/Linux are replaced by `timeout` (seconds) and `equals`/`contains`/`enabled`/`focused`/`checked`; `read_all_text` returns `{text, items, count, backend}`; `Scripts/agentcontroller-mcp-bridge.sh` is removed in favor of `~/.agentcontroller/bin/agentcontroller mcp`; endpoint discovery uses `~/.agentcontroller/mcp-endpoint.json`.
- **Expected measurable impact:** Eliminate red builds/tests immediately, close critical security/data-loss defects across macOS & iOS, delete ~1,500-2,000 duplicate/dead LOC, and reduce observed real-world agent MCP error rate from **9.3%** toward **< 2.5%** (verifiable via `Scripts/audit-sessions.py` on post-v4 sessions).
