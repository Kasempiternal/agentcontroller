# AgentController iOS backend

MCP server that drives **iOS simulators and physical iPhones** alongside the macOS, Windows, and Linux desktop backends. It speaks MCP over stdio and runs on a Mac (Xcode tooling is the transport to the phone).

Derived from [blitzdotdev/iPhone-mcp](https://github.com/blitzdotdev/iPhone-mcp) (MIT, notice retained in [LICENSE](LICENSE), full attribution in [NOTICE](../NOTICE)), then hardened and refactored: the viewer binds loopback only and enforces loopback `Host` and same-origin WebSocket checks, child processes take argument arrays instead of shell strings, tool output is compact JSON, discovery runs in parallel without polluting client caches, WDA requests carry cancellable deadlines, every simctl call has a timeout, screenshots clean up temp files and ship as downscaled JPEG previews (~4x smaller payloads), and the tool surface grew from ten to 36 with MCP annotations on every tool.

Built for agent speed: simulator input and describes speak gRPC directly to `idb_companion` with no Python interpreter in any hot path (the venv-based `idb` CLI survives only as an automatic fallback). Every tap/swipe/keystroke is acknowledged by the simulator (~2ms) instead of fired blind; `describe_screen` answers in ~50-90ms; `tap_element` and `wait_for_element` take a describe-all fast path (~40-90ms on a hit) and fall back to the serialized `ax-scan` grid daemon only when needed; transports prewarm in the background at server start; and element payloads use a compact normalized shape (~60% smaller).

## How it reaches the device

| Target | UI reading | Input | Screenshots |
|---|---|---|---|
| Simulator | `idb_companion` gRPC (direct), `ax-scan` daemon for grid scans, Python `idb` fallback | `idb_companion` gRPC (acked HID), Python `idb` fallback | `simctl io screenshot` |
| Physical iPhone | WebDriverAgent HTTP (`/source`) | WebDriverAgent (W3C actions) | WebDriverAgent |

Physical devices need [WebDriverAgent](https://github.com/appium/WebDriverAgent) built and launched once per boot. `setup_device` walks through it, and the `--setup` CLI flag installs all helper dependencies (`idb`, WDA clone, `ax-scan`) under `~/.agentcontroller/ios`.

## Setup

AgentController.app ships this server and installs it at `~/.agentcontroller/ios-server`. Then, once, install the device helpers:

```bash
node ~/.agentcontroller/ios-server/dist/cli.js --setup   # idb, WebDriverAgent clone, ax-scan
```

From a checkout instead:

```bash
cd iOS
npm ci && npm run build
node dist/cli.js --setup        # installs helpers, registers with Claude Code
```

Or register manually with any MCP client as a stdio server running `node ~/.agentcontroller/ios-server/dist/cli.js`.

## Tools

36 tools. "yes" means natively implemented for that target; "-" means the tool returns an explicit unsupported error explaining the limitation.

| Tool | Simulator | Physical iPhone |
|---|---|---|
| `get_execution_context` | yes | yes |
| `list_devices` | yes | yes |
| `boot_simulator` | yes | - |
| `shutdown_simulator` | yes | - |
| `setup_device` | n/a | yes |
| `get_device_info` | yes | yes |
| `describe_screen` | yes | yes |
| `scan_ui` | yes | yes |
| `wait_for_element` | yes | yes |
| `get_screenshot` | yes | yes |
| `device_action` | yes | yes |
| `device_actions` | yes | yes |
| `tap_element` | yes | yes |
| `read_alert` | - | yes |
| `handle_alert` | - | yes |
| `dismiss_keyboard` | - | yes |
| `lock_screen` | - | yes |
| `unlock_screen` | - | yes |
| `launch_app` | yes | yes |
| `terminate_app` | yes | yes |
| `list_apps` | yes | - |
| `open_url` | yes | yes |
| `install_app` | yes | - |
| `uninstall_app` | yes | - |
| `get_clipboard` | yes | yes* |
| `set_clipboard` | yes | yes* |
| `get_orientation` | - | yes |
| `set_orientation` | - | yes |
| `start_recording` | yes | - |
| `stop_recording` | yes | - |
| `send_push` | yes | - |
| `set_location` | yes | - |
| `set_permission` | yes | - |
| `set_appearance` | yes | - |
| `set_status_bar` | yes | - |
| `set_content_size` | yes | - |

\* iOS pasteboard rules require WebDriverAgent to be the foreground app on a physical device.

- `device_action`/`device_actions` gestures: `tap`, `double-tap`, `swipe` (`fromX`/`toX`, `startX`/`endX`, or `x1`/`x2`), `button` (`HOME`, `LOCK`, `SIDE_BUTTON`, `APPLE_PAY`, `SIRI`, and `VOLUME_UP`/`VOLUME_DOWN` on physical devices), `input-text`, `key`, `key-sequence`.
- `wait_for_element` accepts `timeout` in seconds (default 10; `timeoutMs` also accepted) and optional `role`, returning `{found: true, elapsedMs, elements}` on match or `{found: false, elapsedMs, message}` (non-error, aligned with desktop `wait_for_element`) on timeout.
- `tap_element` accepts optional `role` and 0-based `index` to disambiguate multiple matches.
- `get_screenshot` accepts optional `maxLongestSide`, `quality`, and `outputPath`, and cleans up all temporary files automatically.

Every tool carries MCP annotations (`readOnlyHint`, `destructiveHint`, `openWorldHint`) so clients can gate confirmation on the destructive ones (`terminate_app`, `uninstall_app`, `set_clipboard`, `set_permission`, `shutdown_simulator`).

## Viewer

With a physical device connected, the server hosts a live screen viewer at `http://localhost:5150` (auto-increments if busy). It binds **127.0.0.1 only**, rejects non-loopback `Host` headers on all routes, rejects cross-origin HTTP requests (`Origin` header), and enforces exact same-origin validation on WebSocket upgrades.

## Security

- The MCP transport is stdio; the only listening socket is the loopback-pinned viewer with `Host` and `Origin` checks.
- **WebDriverAgent itself listens unauthenticated on the phone (port 8100)** while running. Anyone who can reach that port (same Wi-Fi network for wireless setups, or the USB tunnel) can drive the device. Prefer USB, and stop WDA when not testing. This is an upstream property of WebDriverAgent, not something this backend can fix.
- See the repository [SECURITY.md](../SECURITY.md) for the full threat model.

## Development

```bash
npm run typecheck   # tsc --noEmit (src + tests)
npm run build       # emit dist/
npm test            # compile and run node --test suite
```

Plain TypeScript, four runtime dependencies (`@modelcontextprotocol/sdk`, `express`, `ws`, `zod`) plus optional `unix-dgram` for gesture overlay events (its absence disables the overlay, never the server).
