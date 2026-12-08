# AgentController v4 Autonomy Rule (Antigravity)

- Whenever `agentcontroller` or `agentcontroller-ios` MCP is connected, execute macOS, browser, and iOS checks yourself in the background instead of handing the user manual steps.
- Target apps using `app` (bundle ID, name, or decimal PID string) or numeric `pid`; `elementId` auto-resolves its app.
- For local pages (`127.0.0.1`, dev servers, local HTML with `allowFile:true`), use `browser:"webkit"` with `screenshot_window {app:"webkit", fullPage:true, outputPath:"/tmp/preview.jpg"}` so rendering stays off-screen and never touches the user's Safari window or Spaces.
- For authenticated Safari flows, use `list_tabs` and `close_tab` instead of shelling out to `osascript`.
- Never steal focus: no `activate_app`, no `foreground:true`, no shell `open` without `-g`, no `osascript` activate/keystrokes, no `open -a Simulator`. The canonical `focus-guard.py` PreToolUse hook enforces the shell rules.
