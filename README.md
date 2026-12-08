# AgentController

<p align="center">
  <img src="Resources/AgentControllerIcon.png" width="180" alt="AgentController icon">
</p>

[![CI](https://github.com/Kasempiternal/agentcontroller/actions/workflows/ci.yml/badge.svg)](https://github.com/Kasempiternal/agentcontroller/actions/workflows/ci.yml)
![Version](https://img.shields.io/badge/version-4.0.0-blue)
![Platform](https://img.shields.io/badge/platform-macOS%2014%2B%20%7C%20Windows%2010%2F11%20%7C%20Linux%20%7C%20iOS-lightgrey)
![Swift](https://img.shields.io/badge/swift-5.10-orange)
![.NET](https://img.shields.io/badge/.NET-9.0-512BD4)
![Python](https://img.shields.io/badge/python-3.11%2B-3776AB)
[![License](https://img.shields.io/badge/license-Apache%202.0-blue)](LICENSE)

**Native app QA automation for AI agents, exposed over MCP (Model Context Protocol).**

AgentController lets Claude Code, Antigravity, or any MCP client drive and *test* native applications on **macOS, Windows, Linux, and iOS** (simulators and physical iPhones). It exposes a portable automation vocabulary for clicking, typing, screenshots, menus, accessibility inspection, assertions, browser tab control, and replayable flows, backed by native platform APIs rather than a browser-only abstraction.

Its defining feature is background-first automation. On macOS, every tool is background-safe by default. On Windows and Linux, accessibility actions run without moving the pointer, while raw-input gestures require explicit `foreground:true` authorization and restore the prior focus and cursor afterward.

## Platform support

| Platform | Native stack | Transport | Distribution |
|---|---|---|---|
| macOS 14+ | Swift, AXUIElement, CGEvent, ScreenCaptureKit, WKWebView | Local HTTP through compiled `agentcontroller mcp` bridge | Signed `.app` and `.dmg` |
| Windows 10/11 | C#/.NET, UI Automation, Win32 `SendInput` | MCP stdio directly | Self-contained `.exe` |
| Linux | Python 3.11+, AT-SPI, ImageMagick `import` / grim | MCP stdio directly | `python3 -m agentcontroller_linux` |
| iOS (simulator + iPhone) | TypeScript/Node, `idb`, native AX scanner, WebDriverAgent | MCP stdio directly (runs on the Mac) | `node dist/cli.js` |

The three desktop backends register the same 52-tool contract defined in [`contracts/desktop-tools.json`](contracts/desktop-tools.json). Windows and Linux implement 47 natively and return explicit unsupported errors for five macOS-only operations (`reset_app_state`, `start_recording`, `stop_recording`, `list_tabs`, `close_tab`); see the [Windows guide](Windows/README.md) and [Linux guide](Linux/README.md) for platform-specific behavior. The iOS backend registers its own 36-tool surface shaped for phones (gestures, hardware buttons, device lifecycle) rather than force-fitting the desktop vocabulary; see the [iOS guide](iOS/README.md). Snapshot, click, and type auto-route to WebKit, CDP, bpy, idb, or native accessibility from the target identity; you do not pick Playwright vs AX.

---

## Table of contents

- [Highlights](#highlights)
- [Platform support](#platform-support)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Installation](#installation)
- [Setup](#setup)
- [Migrating to v4](#migrating-to-v4)
- [Quick start](#quick-start)
- [Command line](#command-line)
- [Fully-background QA](#fully-background-qa)
- [Tool catalog](#tool-catalog)
- [Security](#security)
- [Development](#development)
- [Troubleshooting](#troubleshooting)
- [Contributing](CONTRIBUTING.md)
- [Credits and prior art](#credits-and-prior-art)
- [License](#license)

## Highlights

- **52 desktop MCP tools** driven by a single canonical JSON contract (`contracts/desktop-tools.json`) covering app control, AX inspection, input, assertions, screenshots, video recording, menus, clipboard, windows, browser tabs (`list_tabs`, `close_tab`), replayable flows, and dynamic backend routing (`inspect_capabilities`, `run_app_code`). See the generated [Tool Reference](docs/TOOLS.md), plus the **36-tool iOS backend** for simulators and physical iPhones ([iOS guide](iOS/README.md)).
- **Off-screen WebKit view for local pages**: `browser:"webkit"` renders a page in real WebKit inside the app with no window on any Space, no focus, light or dark color scheme, custom width and pixel ratio, persistent cookie profiles, selector-based clicking/typing/reading, `fullPage` + `outputPath` screenshots, and async `run_app_code`.
- **One surface, auto-routed backends**: pass a bundle ID, `app` or integer `pid`, URL, or simulator UDID. A unified `TargetResolver` handshakes and routes to WebKit, CDP (web), bpy (Blender), idb/WDA (iOS), or native AX. Passing `elementId` auto-resolves the owning app.
- **Background by default**: apps launch without activating, input is delivered per-process (`CGEvent.postToPid`) or via pure AX actions, menus are resolved by *reading* the AX tree, and screenshots read the window's own backing store (works even fully covered or hidden).
- **Real assertions**: `assert_visible` / `assert_not_visible` / `assert_value` poll until satisfied (with unified `timeout` in seconds), never invalidate handles on `assert_not_visible`, and return MCP `isError` on failure so an agent's control loop gets an unambiguous PASS/FAIL.
- **Stable element handles**: `snapshot` returns a compact `[{id, role, label, enabled, frame}]` list; interaction tools accept `elementId` for O(1) reuse without re-searching.
- **Token-lean by design**: JPEG screenshots with a size cap by default (`outputPath` writes straight to disk without bloating context), compact snapshots instead of full trees, and text extraction instead of OCR.
- **Replayable flows**: record a sequence once (`save_flow`), re-run it as a regression test (`run_saved_flow`).
- **Hardened transport & focus guard**: loopback-only HTTP listener, atomic `mcp-endpoint.json` with per-launch 256-bit bearer token, DNS-rebinding defenses, and a shared hardened `focus-guard.py` hook for both Claude Code and Antigravity. See [Security](#security).

## How it works

```
MCP client ──stdio──▶ agentcontroller mcp ──HTTP POST──▶ AgentController.app
(Claude / AGY)       (~/.agentcontroller/bin/)  localhost   (menu-bar app)
                                                                 │
                                                  Accessibility API + CGEvent
                                                  ScreenCaptureKit + WKWebView
                                                                 │
                                                                 ▼
                                                          App under test
```

AgentController runs as a menu-bar app (`LSUIElement`, no Dock icon) hosting a bespoke HTTP + JSON-RPC 2.0 server on a random loopback port. The compiled `agentcontroller mcp` CLI subcommand translates MCP stdio to HTTP over the shared `LoopbackClient`, re-resolving `~/.agentcontroller/mcp-endpoint.json` (port + auth token) automatically so rebuilding or restarting AgentController never kills an active agent session.

| Module | Responsibility |
|---|---|
| `Sources/CoreJSON` | Leaf JSON values, atomic endpoint metadata, `OnceLatch`, shared paths, `LoopbackClient` |
| `Sources/App` | Menu-bar app, permissions UX, server lifecycle, `SetupManager` |
| `Sources/CLI` | Compiled `agentcontroller` CLI and sole MCP stdio bridge (`agentcontroller mcp`) |
| `Sources/MCPServer` | Loopback HTTP listener, JSON-RPC 2.0 dispatcher, bearer auth |
| `Sources/MCPTools` | Unified `TargetResolver`, `HandleRegistry`, `WebPageDriver`, and the 52 desktop tool handlers |
| `Sources/AccessibilityEngine` | AX tree walking/search, input synthesis, window/app management |
| `Sources/ScreenCapture` | ScreenCaptureKit screenshots, video recording, content caching |
| `Windows/` | C#/.NET UI Automation MCP stdio server (`agentcontroller-windows.exe`) |
| `Linux/` | Python AT-SPI MCP stdio server (`python3 -m agentcontroller_linux`) |
| `iOS/` | TypeScript/Node simulator and physical iPhone MCP stdio server (`agentcontroller-ios`) |

## Requirements

**macOS:** macOS 14 Sonoma or later on Apple Silicon, plus Xcode 16 / Swift 5.10+ and a stable code-signing identity when building from source. Recording requires the macOS 15 SDK to compile and is runtime-gated to macOS 15+.

**Windows:** Windows 10 or 11 and the .NET 9 SDK for source builds. The default publish command produces a self-contained x64 executable, so target machines do not need a separate .NET installation.

**Linux:** Python 3.11 or newer. Runtime is the standard library only. Optional system packages: `python3-gi` and `gir1.2-atspi-2.0` for AT-SPI, ImageMagick (`import`/`convert`) on X11, `grim` on Wayland.

## Installation

Clone once for any platform:

```bash
git clone https://github.com/Kasempiternal/agentcontroller.git
cd agentcontroller
```

### macOS

```bash
# Full release: Developer ID sign + notarize + staple + DMG + install
./build.sh

# Signed but not notarized (day-to-day iteration; Gatekeeper warns once)
./build.sh --skip-notarize

# Ad-hoc dev mode (fastest, but TCC grants do NOT persist across rebuilds)
./build.sh --dev

# Preflight checks only (focus-guard self-test, architecture guardrails, contract)
./build.sh --check
```

`build.sh` compiles with `-warnings-as-errors`, signs, atomically installs `/Applications/AgentController.app`, installs `~/.agentcontroller/bin/agentcontroller` and the iOS MCP server, sets up Claude Code (skip with `AGENTCONTROLLER_SKIP_CLAUDE=1`), and relaunches the app in the background. A DMG install carries the same components and installs them at launch.

### Windows

```powershell
.\Windows\build.ps1
.\Windows\smoke.ps1 -Server .\Windows\publish\win-x64\agentcontroller-windows.exe
```

Register `Windows\publish\win-x64\agentcontroller-windows.exe` directly as an MCP stdio server. Full configuration and the elevated interactive integration test are documented in [Windows/README.md](Windows/README.md).

### Linux

```bash
pip install -e Linux/
./Linux/smoke.sh
```

Register with an MCP client using `command` plus `args` (Cursor CLI / `.mcp.json`):

```json
{
  "mcpServers": {
    "agentcontroller-linux": {
      "command": "python3",
      "args": ["-m", "agentcontroller_linux"]
    }
  }
}
```

After the editable install, the `agentcontroller-linux` console script is equivalent. Without pip, set `PYTHONPATH=Linux/src`. AT-SPI, capture helpers, and compositor limits are documented in [Linux/README.md](Linux/README.md).

The default signing identity is set at the top of `build.sh`; override per-invocation with:

```bash
SIGN_ID='Apple Development: Your Name (TEAMID1234)' ./build.sh --skip-notarize
```

For notarized release builds, store notarization credentials once (create an app-specific password at [appleid.apple.com](https://appleid.apple.com) first):

```bash
xcrun notarytool store-credentials agentcontroller-notary \
  --apple-id <your-apple-id> --team-id <your-team-id> --password <app-specific-password>
```

### Why signing matters

macOS TCC keys Accessibility and Screen Recording grants to the signing identity's **Team ID**. Signing with any stable certificate (Developer ID *or* Apple Development, same team) means you grant the permissions **once** and they survive every rebuild. Ad-hoc signing (`--dev`) keys grants to the binary hash, which changes on every compile.

## Setup

**1. Grant permissions (one time).** On first launch AgentController prompts for the two permissions it needs. Grant them to **AgentController.app** (not your terminal):

- *System Settings -> Privacy & Security -> Accessibility -> AgentController*
- *System Settings -> Privacy & Security -> Screen Recording -> AgentController*

**2. Set up Claude Code (one command).**

```bash
~/.agentcontroller/bin/agentcontroller install-claude          # install or refresh
~/.agentcontroller/bin/agentcontroller install-claude --check  # verify, change nothing
```

It registers both MCP servers (`agentcontroller` via `~/.agentcontroller/bin/agentcontroller mcp`, and `agentcontroller-ios` via the bundled iOS server) at user scope, and installs the **autonomy pack**:

- a managed block in `~/.claude/CLAUDE.md` instructing Claude to use AgentController in the background for logins, forms, dashboards, and device QA, asking you only for 2FA, captchas, payments, missing secrets, or irreversible actions;
- the `agentcontroller` skill (`~/.claude/skills/agentcontroller`) with v4 playbooks;
- the hardened `PreToolUse` `focus-guard.py` hook that refuses focus-stealing shell commands (`open` without `-g`, `osascript` activate/keystrokes/heredocs/`.scpt`, `Simulator.app`, wrappers like `env`/`bash -c`/`xargs`/`find -exec`) and points to the background tool instead. Append `# agentcontroller:allow-focus` as a trailing comment when you explicitly ask to bring something forward.

Every modified file is backed up to `~/.agentcontroller/backups/`; `--uninstall` removes the rule, hook, and skill.

**2b. Set up Antigravity (one command).**

```bash
bash Integrations/antigravity/install.sh          # install or refresh
bash Integrations/antigravity/install.sh --check  # verify, change nothing
```

This registers `agentcontroller` and `agentcontroller-ios` in Antigravity's MCP config, installs the autonomy rule, and wires the exact same canonical `Integrations/claude/hooks/focus-guard.py` hook for `run_command`. See [Integrations/antigravity/README.md](Integrations/antigravity/README.md).

To register manually with Claude Code at user scope:

```bash
claude mcp add --scope user agentcontroller -- ~/.agentcontroller/bin/agentcontroller mcp
claude mcp add --scope user agentcontroller-ios -- node ~/.agentcontroller/ios-server/dist/cli.js
```

Or per-project, by copying `.mcp.json.example` to `.mcp.json`:

```json
{
  "mcpServers": {
    "agentcontroller": {
      "command": "/Users/<you>/.agentcontroller/bin/agentcontroller",
      "args": ["mcp"]
    }
  }
}
```

**3. Verify.** Restart your MCP client; the tools appear as `mcp__agentcontroller__*`. Run `check_permissions` to verify `"allGranted": true`. (Auto-start on login: *System Settings -> General -> Login Items -> add AgentController*.)

## Migrating to v4

Version 4.0.0 is an intentional breaking cleanup documented in [`docs/adr/ADR-001-v4-contract-and-architecture.md`](docs/adr/ADR-001-v4-contract-and-architecture.md):

- **Bridge retired:** `Scripts/agentcontroller-mcp-bridge.sh` is deleted. Update any `.mcp.json` or MCP client registration to `"command": "/Users/<you>/.agentcontroller/bin/agentcontroller"` with `"args": ["mcp"]`.
- **Two duplicate desktop operations removed:** use `snapshot` instead of `describe_screen`, and `swipe` instead of `drag_drop`.
- **Two browser tab operations added:** `list_tabs` and `close_tab` (native on macOS Safari/WebKit/CDP; explicit unsupported errors on Windows and Linux).
- **Unified parameters:** `timeout` is now in seconds everywhere (replacing `timeoutMs` on `wait_for_element` and `assert_*`), `assert_value` uses `expected` + `matchMode` (`equals`/`contains`), `scroll` uses `deltaX`/`deltaY`, `read_all_text` returns a string list with `role` filter, `run_app_code` uses `code`, and `pid` is accepted alongside `app` on all app-targeted tools.
- **Screenshot options:** `screenshot_window` and `screenshot_element` support `fullPage` (WebKit/CDP) and `outputPath` (save directly to disk); defaults are `maxWidth: 1280` and `quality: 0.75`.

See [CHANGELOG.md](CHANGELOG.md) for the complete list of v4 changes.

## Quick start

A typical QA exchange with an agent:

> *"Launch MyApp and verify the onboarding flow works, while I keep working."*

Under the hood the agent composes tools like this:

```jsonc
// 1. Start the app WITHOUT stealing focus
{ "tool": "launch_app", "args": { "bundleId": "com.example.MyApp" } }

// 2. (optional) Make it completely invisible for the whole run
{ "tool": "hide_app", "args": { "app": "com.example.MyApp" } }

// 3. See what's on screen: compact list with stable ids e1, e2, ...
{ "tool": "snapshot", "args": { "app": "com.example.MyApp" } }

// 4. Interact by handle (auto-resolves app) or selector
{ "tool": "click",     "args": { "elementId": "e7" } }
{ "tool": "type_text", "args": { "app": "com.example.MyApp", "role": "AXTextField", "text": "hello" } }

// 5. Assert: isError on failure makes PASS/FAIL unambiguous
{ "tool": "assert_visible", "args": { "app": "com.example.MyApp", "labelContains": "Welcome", "timeout": 5 } }

// 6. Visual evidence (works while hidden/covered; pass outputPath to save to disk)
{ "tool": "screenshot_window", "args": { "app": "com.example.MyApp" } }

// 7. Save the sequence as a regression test
{ "tool": "save_flow", "args": { "name": "onboarding-smoke", "steps": [ /* ... */ ] } }
```

Selector matchers (`role`, `title`, `titleContains`, `identifier`, `value`, `description`, `descriptionContains`, `labelContains`, `index`) are accepted consistently across interaction, assertion, and inspection tools. Tip: use `labelContains` when you can see text on screen but don't know which AX attribute carries it, since SwiftUI varies.

## Command line

Everything above assumes an MCP client. There is also a plain CLI, so a shell script, a Makefile, or a person poking at an app can drive the same tools with nothing else installed. `build.sh` puts it at `~/.agentcontroller/bin/agentcontroller`:

```bash
export PATH="$HOME/.agentcontroller/bin:$PATH"

agentcontroller status                      # app running? permissions granted?
agentcontroller tools menu                  # the tool list, filtered
agentcontroller describe navigate_menu      # one tool's parameters

agentcontroller snapshot app=com.apple.TextEdit
agentcontroller click app=com.apple.TextEdit role=AXButton title=Save
agentcontroller navigate_menu app=com.apple.TextEdit menuPath:='["Format","Make Plain Text"]'
agentcontroller screenshot_window app=com.apple.Safari -o shot.jpg
```

`key=value` is typed from the tool's own schema, and `pid=<int>` works directly on every app-targeted tool. `key:=<json>` passes literal JSON for arrays and objects.

It is a **client of the running app**, not a second implementation: same loopback endpoint, same single Accessibility and Screen Recording grant, same Focus Guard.

Exit codes make it scriptable without parsing prose: `0` the tool did what was asked, `1` it ran and reported failure, `2` a usage or transport problem:

```bash
agentcontroller assert_visible app=com.example.App labelContains=Welcome \
  && echo PASS || echo FAIL
```

## Fully-background QA

Every tool is background-safe by default. A full test run happens while the user keeps working in another app, with their focus, cursor, and key window untouched:

- `launch_app` / `open_url` start apps **without activating** them (`foreground: true` to opt out)
- Input goes through `CGEvent.postToPid` (per-process queue) or pure AX actions, never the global HID stream and never a cursor warp
- `navigate_menu` resolves the menu tree by **reading** it; no menu ever opens on screen
- Screenshots and video read the window's own backing store: the tested window can be **fully covered** by the user's windows and capture stays correct
- `hide_app` makes the tested app completely invisible; interactions and even screenshots keep working (ScreenCaptureKit renders hidden windows fresh)

Verified limitations, also stated in the tool descriptions so agents self-correct:

| Limitation | Workaround |
|---|---|
| macOS hides windows on an **inactive Space** from the accessibility layer entirely; with one app fullscreen, every other app reports zero AX windows | `list_windows` recovers them from the focused-window attribute and the window server and labels each entry's `source`; they can be screenshot by `windowTitle`, while only `source: "accessibility"` entries can be moved, resized, or addressed by `windowIndex`. Bring the Space forward for full access, or use `browser:"webkit"` for local pages. |
| An app that has **never been frontmost** exposes no focused window either, so `snapshot` can only reach its menu bar | `snapshot` reports `root: "application"` with a warning rather than passing menu items off as screen content |
| Some apps (Safari most reliably) release their window's backing surface while it is off-screen, so it cannot be captured | `screenshot_window` names the cause instead of surfacing the raw ScreenCaptureKit error; use `browser:"webkit"`, `screenshot_screen`, `unhide_app`, or read the UI with `snapshot` / `read_all_text` |
| Minimized windows cannot be captured | `restore_window` first (makes the window visible again) |
| Clipboard / responder-chain commands (Cmd+C/V, Copy/Paste menu items) no-op without an active app | `navigate_menu` detects disabled items and returns an error rather than a false success. For `send_shortcut` equivalents, verify with `read_text` / `assert_value`, or `activate_app` briefly for paste flows |
| PID-targeted drags/swipes can desync on apps that poll the real pointer | Set `foreground: true` for that gesture |

The single intentionally focus-changing tool is `activate_app`; everything else only escalates behind an explicit `foreground: true`. **Focus Guard** (default on, toggle in the menu bar) turns that convention into a hard guarantee: while enabled, the dispatcher refuses `activate_app` and every `foreground:true` call with an error that points the agent back to the background-safe path.

## Tool catalog

52 tools. Full parameter documentation is generated from [`contracts/desktop-tools.json`](contracts/desktop-tools.json) into **[docs/TOOLS.md](docs/TOOLS.md)**.

| Category | Tools |
|---|---|
| App control | `list_apps` · `launch_app` · `quit_app` · `activate_app` · `hide_app` · `unhide_app` · `get_frontmost_app` · `open_url` · `reset_app_state` |
| Browser tabs | `list_tabs` · `close_tab` |
| Snapshot & handles | `snapshot` |
| Inspection | `get_element_tree` · `find_elements` · `get_element_attributes` · `get_focused_element` · `wait_for_element` |
| Assertions | `assert_visible` · `assert_not_visible` · `assert_value` |
| Text | `read_text` · `read_all_text` |
| Input | `click` · `double_click` · `right_click` · `type_text` · `send_shortcut` · `scroll` · `scroll_until_visible` · `swipe` |
| Windows | `list_windows` · `get_window_bounds` · `set_window_bounds` · `minimize_window` · `restore_window` |
| Screenshots & video | `screenshot_window` · `screenshot_element` · `screenshot_screen` · `start_recording` · `stop_recording` |
| Menus | `navigate_menu` · `get_menu_structure` |
| Clipboard | `get_clipboard` · `set_clipboard` |
| Flows | `run_steps` · `save_flow` · `list_flows` · `run_saved_flow` |
| System | `check_permissions` |
| Routing | `inspect_capabilities` · `run_app_code` |

## Security

The HTTP server is pinned to **IPv4 loopback** (never `0.0.0.0`), so it is unreachable from the network. Every request must carry `Authorization: Bearer <token>`. The server generates a fresh 256-bit token per launch and publishes port + token atomically to `~/.agentcontroller/mcp-endpoint.json` (mode `0600`), with the compiled `agentcontroller mcp` bridge re-resolving it automatically after restarts. Bearer comparison is constant-time. Requests carrying an `Origin` header or a non-loopback `Host` are rejected (`403`) to defeat DNS rebinding from a browser. Request bodies are size-capped (16 MiB), Content-Length is validated strictly, and reads are deadline-bounded (slowloris protection).

WebKit and CDP `run_app_code` enforce per-origin consent and cap serialized return payloads. Destructive operations are opt-in: `reset_app_state` only deletes an app's sandbox container behind an explicit `wipeData: true` flag, and the clipboard tools warn that they touch system-wide state.

The Windows and Linux backends speak MCP over stdio and open **no listening socket**, so the loopback and token considerations above do not apply to them. The iOS backend is stdio too; its live-screen viewer binds loopback only and validates `Origin` and `Host` headers, and WebDriverAgent's own unauthenticated port on the phone is called out in the [iOS guide](iOS/README.md). Automating an app means reading its contents, and screenshots capture whatever is on screen; see [SECURITY.md](SECURITY.md) for the full threat model, what is explicitly out of scope, and how to report a vulnerability privately.

## Development

- Swift Package Manager, Swift 5.10+, **no third-party dependencies** on macOS or Windows (no `.package(url:)`, no `PackageReference`). Linux is Python 3.11+ stdlib at runtime; AT-SPI comes from optional system PyGObject.
- Entry point: `Sources/App/AppDelegate.swift`; Info.plist is injected at link time via `-sectcreate` (see `Package.swift`).
- Rebuild loop: edit -> `./build.sh --skip-notarize` -> atomic swap in `/Applications` -> `agentcontroller mcp` reconnects automatically and tools keep working in any open session.
- Copy `.mcp.json.example` to `.mcp.json` for a project-scoped server; `.mcp.json` is gitignored because the client requires a machine-specific absolute path.

```bash
swift build                                          # debug build
swift test                                           # unit tests
swift build -c release -Xswiftc -warnings-as-errors  # what CI and build.sh run

./Scripts/check-tool-contract.sh                     # schema-deep contract + docs parity across all backends
./Scripts/arch-guardrails.sh                         # Day-1 module DAG + retired-file + focus-guard checks
python3 Scripts/generate-tools-doc.py --check        # verify docs/TOOLS.md matches contracts/desktop-tools.json
python3 -I Integrations/claude/hooks/focus-guard.py --self-test
PYTHONPATH=Linux/src python3 -m unittest discover -s Linux/tests -v
python3 Scripts/audit-sessions.py --since 30d        # mine local agent transcripts for tool failure telemetry
```

`contracts/desktop-tools.json` is the single source of truth for the 52 desktop tools. `Scripts/generate-tools-doc.py` renders `docs/TOOLS.md` deterministically from the contract, `Scripts/check-tool-contract.sh` enforces parity across Swift, C#, Python, TypeScript (`iOS/`), generated docs, and prose tool counts, and `Scripts/arch-guardrails.sh` locks the SwiftPM module DAG and prevents retired legacy files from creeping back in.

CI (`.github/workflows/ci.yml`) runs five jobs per push: the contract check, architecture guardrails, `focus-guard.py --self-test`, and `shellcheck` on Ubuntu; the iOS backend's TypeScript typecheck, unit tests, and build on Ubuntu; the Swift release build (`-warnings-as-errors`), `swift test`, and `ax-scan.m` compile check on macOS 15; the .NET build plus MCP protocol smoke on Windows; and the Python compile, unit tests (including deep JSON schema parity), and MCP smoke on Ubuntu.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Tools don't appear in Claude Code / Antigravity | Is AgentController running (menu-bar icon)? Re-run `install-claude` or `Integrations/antigravity/install.sh` and restart the client |
| `AgentController is not running` errors from the bridge | Launch `/Applications/AgentController.app`; `agentcontroller mcp` retries automatically on the next request |
| `check_permissions` shows a missing grant | Re-grant in System Settings -> Privacy & Security; make sure the grant is for **AgentController.app**, not your terminal |
| Permissions reset after a rebuild | You built with `--dev` (ad-hoc). Use a real certificate so the Team ID stays stable |
| `Signing identity not found` from `build.sh` | Pass your own: `SIGN_ID='Apple Development: ...' ./build.sh --skip-notarize` |
| Screenshot of a minimized window fails | By design: `restore_window` first |
| Clicks "succeed" but nothing happens | Check the result for an off-target `warning`; the coordinates may be outside the app's windows |
| An app ignores PID-targeted input (some Electron apps, games) | Retry the same tool with `foreground: true` |
| Linux `check_permissions` shows `displayServer: none` | The process has no `DISPLAY` or `WAYLAND_DISPLAY`. Run it in a graphical session or under `xvfb-run` |
| Linux screenshots fail | X11 needs ImageMagick `import`; Wayland needs `grim`. `check_permissions` reports `screenshotBackend` |

## Credits and prior art

AgentController did not start from a blank page, and it is worth being precise about what came from where in both directions.

**Original to this project** are three of the four backends and the thing that binds them: the macOS backend (Swift, AXUIElement, CGEvent, ScreenCaptureKit, WKWebView) with its background-first automation model that drives an app without stealing focus, cursor, or frontmost window; the Windows backend (C#/.NET, UI Automation, Win32 `SendInput`) with its explicit foreground-authorization rule for raw input; the Linux backend (Python, AT-SPI, ImageMagick `import` / grim) with the same 52-tool stdio contract; and the canonical tool contract enforced in CI by [`Scripts/check-tool-contract.sh`](Scripts/check-tool-contract.sh) because the backends share no code and nothing else would keep them honest.

**The interaction model comes from [Maestro](https://github.com/mobile-dev-inc/maestro) (mobile.dev, Apache-2.0).** Maestro's insight is that UI automation should be *tolerant*: a step waits for the interface to settle rather than failing on the first miss, and automation is expressed as reusable flows instead of one-shot commands. Both ideas are adopted here: every interaction runs an implicit find-and-retry loop, and `save_flow` / `run_saved_flow` make a recorded sequence a replayable regression test. **No Maestro source code is used.** Maestro targets mobile platforms on the JVM; the backends here are independent implementations against native platform APIs.

**The iOS backend started as [blitzdotdev/iPhone-mcp](https://github.com/blitzdotdev/iPhone-mcp) (MIT).** That subtree in [`iOS/`](iOS/README.md) derives from upstream code, and the original MIT license and copyright notice are retained verbatim at [`iOS/LICENSE`](iOS/LICENSE). It has been substantially rewritten and modularized since.

The largest change is the transport. Upstream drove the simulator by shelling out to the Python `fb-idb` CLI once per call. The hot paths here instead speak **gRPC directly to `idb_companion`** against a vendored protobuf, with HID event construction ported from `fb-idb`'s `hid.py`. Taps are acknowledged by the simulator in ~2ms rather than fired blind, and `describe_screen` answers in ~50-90ms. `fb-idb` survives as a fallback tier, reached through a warm `idb shell` framed as a request/response protocol over the `SUCCESS=` sentinel it prints after every command, with one-shot `idb` as a last resort.

Alongside that: loopback-only viewer binding with `Origin`/`Host` validation, argument-array process spawning instead of shell interpolation for tainted UDIDs and bundle IDs, deadlines on WebDriverAgent and `simctl` calls, serialized `ax-scan` framing, parallel device discovery, downscaled JPEG previews, and a 36-tool mobile surface.

Full attribution, including third-party runtime dependencies, is in [NOTICE](NOTICE).

## License

Licensed under the [Apache License 2.0](LICENSE).

The `iOS/` subtree additionally carries its upstream [MIT license](iOS/LICENSE), which is retained as required; that code remains available under MIT. Attribution notices are in [NOTICE](NOTICE), as Apache-2.0 section 4(d) requires redistributors to carry them forward.
