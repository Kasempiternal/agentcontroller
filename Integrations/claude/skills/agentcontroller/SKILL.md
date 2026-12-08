---
name: agentcontroller
description: Do it yourself with the AgentController MCP instead of handing the user a step. Use BEFORE asking the user to open a page, log in, paste or fetch a key/token/id, click or approve something in a browser, finish a CLI/OAuth login, check a dashboard or console, reply in a desktop app, or look at an iPhone/simulator. Works in the background with the user's saved logins and never takes focus.
---

# AgentController: operate this Mac yourself

When `mcp__agentcontroller__*` is connected you can drive Safari, Chrome, WebKit, any native app, and (through `mcp__agentcontroller-ios__*`) simulators and connected iPhones **in the background**: the user's frontmost app, cursor, and Space never change. Asking the user to do a step this can do is a failure, not caution.

## 1. Load the tools in one call

```
ToolSearch select:mcp__agentcontroller__open_url,mcp__agentcontroller__snapshot,mcp__agentcontroller__run_steps,mcp__agentcontroller__read_all_text,mcp__agentcontroller__click,mcp__agentcontroller__type_text,mcp__agentcontroller__screenshot_window,mcp__agentcontroller__list_apps,mcp__agentcontroller__wait_for_element,mcp__agentcontroller__launch_app,mcp__agentcontroller__list_tabs,mcp__agentcontroller__close_tab
```

Devices: add `mcp__agentcontroller-ios__get_execution_context,scan_ui,tap_element,device_actions,get_screenshot,wait_for_element,setup_device`.

## 2. The v4 loop

1. `open_url {url, browser:"safari"|"chrome"|"webkit"}` or `snapshot {app:"Safari", url}`. Opens in the background, waits for load, and uses saved logins on Safari/Chrome. No browser named uses the user's default browser.
2. In v4:
   - Pass either `app` or numeric `pid` on any app tool.
   - `elementId` auto-resolves its app/backend.
   - WebKit and CDP `click`, `double_click`, `type_text`, `read_text`, and `screenshot_element` accept selectors directly (no mandatory `snapshot` round-trip inside `run_steps`).
   - `list_tabs` and `close_tab` inspect and clean up authenticated Safari, attached Chrome, and WebKit tabs without shelling out to AppleScript.
   - `screenshot_window` supports `fullPage:true` (WebKit & CDP full document capture) and `outputPath` (write directly to disk without base64 context bloat; defaults are JPEG 1280px, quality 0.75).
   - `assert_not_visible` is non-mutating on WebKit so live `elementId` handles stay valid.
   - `run_app_code` wraps JS in an async function (supports `return` and top-level `await`), reports full error messages + stack traces, caps output with `maxOutputBytes`/`outputPath`, and scopes `consent:true` per origin.
3. For local pages (`127.0.0.1`, dev servers, local `.html` with `allowFile:true`) at any width, DPR, or theme:
   `open_url {url, browser:"webkit", width:390, height:844, colorScheme:"dark", deviceScaleFactor:2}` followed by `snapshot` / `run_steps` / `screenshot_window {app:"webkit", fullPage:true, outputPath:"/tmp/preview.jpg"}`.
   Use real Safari only when the page requires the user's existing logins.

## 3. Playbooks

| Task | Do this |
|---|---|
| Key/token/id from a dashboard (App Store Connect, Supabase, Vercel, Stripe, AWS) | Open the page in Safari/Chrome, read or create the key, store it where the project keeps secrets. Use `list_tabs` to locate an already open authenticated tab and `close_tab` to clean up when done. |
| CLI OAuth login (`wrangler login`, `codex login`, `gh auth login --web`, MCP OAuth) | Run the CLI in the background, `open_url` its URL, click Allow/Authorize with the saved session, read any redirect URL with `list_tabs` / `read_all_text`. |
| Form, console setting, or dashboard check | `snapshot` + one `run_steps`; verify with `assert_visible` / `assert_value` / `read_all_text` / `screenshot_window`. |
| Native macOS desktop app | `launch_app` (background) or target running app by bundle ID/name/`pid`; `snapshot`; `run_steps`. |
| iPhone or iOS Simulator | `get_execution_context` -> `setup_device` once per physical phone -> `scan_ui` / `tap_element` / `get_screenshot`. |
| Local web/HTML QA (responsive widths, light/dark, full-page screenshot) | `open_url {url, browser:"webkit", width, colorScheme, allowFile}` then `screenshot_window {app:"webkit", fullPage:true, outputPath}`. |

## 4. When the user is genuinely needed

Ask **only** for: a login with no saved session, 2FA codes, a captcha, a secret that exists nowhere readable, a payment or legal acceptance, an irreversible action nobody authorized, or physical/audio actions (Face ID, plugging in a cable). Ask once with the page already open in the background.

## 5. Never take focus

Banned: `activate_app`, `foreground:true`, shell `open` without `-g`, `osascript` activate / set frontmost / System Events keystrokes or clicks / opaque `.scpt`, `open -a Simulator` (or `Simulator.app` by path), `bringToFront()`. The PreToolUse hook enforces the shell rules; `# agentcontroller:allow-focus` works only as a trailing comment when the user asked to see it in front.

## 6. If AgentController looks down

- Run `open -g -j /Applications/AgentController.app`, then `~/.agentcontroller/bin/agentcontroller status`.
- Verify setup with `~/.agentcontroller/bin/agentcontroller install-claude --check`.
- Never fall back to asking the user to perform the step by hand.
