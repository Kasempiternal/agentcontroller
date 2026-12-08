# Tool Reference

Generated from `contracts/desktop-tools.json` (v4.0.0). Do not edit by hand; run `python3 Scripts/generate-tools-doc.py`.

Desktop contract: **52 tools** (24 read-only, 3 destructive). macOS implements all 52 natively; Windows and Linux implement 47 natively and return explicit unsupported errors for `close_tab`, `list_tabs`, `reset_app_state`, `start_recording`, `stop_recording`.

## Cross-platform v4 conventions

- **Target identification:** Every app-targeting tool accepts `app` (bundle ID, app name, decimal PID string, URL, or simulator UDID) or numeric `pid`. When `elementId` is supplied, the target app is resolved automatically from the handle registry.
- **Timeouts:** All timeout parameters (`timeout`, `pollInterval`) are in **seconds** across macOS, Windows, and Linux.
- **WebKit target (`browser:"webkit"`):** Off-screen WebKit view inside AgentController on macOS (no window, no Space, no focus). Supports `profile`, `page`, `width`, `height`, `deviceScaleFactor`, `colorScheme`, `allowFile`, `settleMs`, and `reload`.
- **Screenshots:** Default `format:"jpeg"`, `maxLongestSide:1280`, `quality:0.75`. Pass `outputPath` to write directly to disk without inline base64, and `fullPage:true` on `screenshot_window` for full scrollable WebKit/CDP documents.

## Index

| Category | Tools |
|---|---|
| App control | [`activate_app`](#activate_app) · [`get_frontmost_app`](#get_frontmost_app) · [`hide_app`](#hide_app) · [`launch_app`](#launch_app) · [`list_apps`](#list_apps) · [`open_url`](#open_url) · [`quit_app`](#quit_app) · [`reset_app_state`](#reset_app_state) · [`unhide_app`](#unhide_app) |
| Browser tabs | [`close_tab`](#close_tab) · [`list_tabs`](#list_tabs) |
| Snapshot | [`snapshot`](#snapshot) |
| Inspection | [`find_elements`](#find_elements) · [`get_element_attributes`](#get_element_attributes) · [`get_element_tree`](#get_element_tree) · [`get_focused_element`](#get_focused_element) · [`wait_for_element`](#wait_for_element) |
| Assertions | [`assert_not_visible`](#assert_not_visible) · [`assert_value`](#assert_value) · [`assert_visible`](#assert_visible) |
| Input | [`click`](#click) · [`double_click`](#double_click) · [`perform_action`](#perform_action) · [`right_click`](#right_click) · [`scroll`](#scroll) · [`scroll_until_visible`](#scroll_until_visible) · [`send_shortcut`](#send_shortcut) · [`swipe`](#swipe) · [`type_text`](#type_text) |
| Windows | [`get_window_bounds`](#get_window_bounds) · [`list_windows`](#list_windows) · [`minimize_window`](#minimize_window) · [`restore_window`](#restore_window) · [`set_window_bounds`](#set_window_bounds) |
| Screenshots & video | [`screenshot_element`](#screenshot_element) · [`screenshot_screen`](#screenshot_screen) · [`screenshot_window`](#screenshot_window) · [`start_recording`](#start_recording) · [`stop_recording`](#stop_recording) |
| Menus | [`get_menu_structure`](#get_menu_structure) · [`navigate_menu`](#navigate_menu) |
| Clipboard | [`get_clipboard`](#get_clipboard) · [`set_clipboard`](#set_clipboard) |
| Flows | [`list_flows`](#list_flows) · [`run_saved_flow`](#run_saved_flow) · [`run_steps`](#run_steps) · [`save_flow`](#save_flow) |
| System | [`check_permissions`](#check_permissions) |
| Routing | [`inspect_capabilities`](#inspect_capabilities) · [`run_app_code`](#run_app_code) |
| Text extraction | [`read_all_text`](#read_all_text) · [`read_text`](#read_text) |

## App control

### `activate_app`

Bring a running application to the foreground. Refused while Focus Guard is enabled.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `{activated, pid}.`

### `get_frontmost_app`

Return the currently frontmost (active) application's name, bundle ID, and PID.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

*No parameters.*

**Returns:** `{name, bundleId, pid}.`

### `hide_app`

Hide all windows of a running application so background QA runs invisibly.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `{hidden, pid}.`

### `launch_app`

Launch an application by bundleId or executable path. Background-safe by default; set foreground:true to activate on launch.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `arguments` | array<string> | no | - | Optional command-line arguments |
| `bundleId` | string | no | - | Application bundle identifier (e.g. 'com.apple.TextEdit') or desktop ID |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `path` | string | no | - | Direct executable or .app path when bundleId is not used |
| `paths` | array<string> | no | - | Optional file or document paths to open with the launched app |

**Returns:** `{launched, pid, bundleId?, name?, activated}.`

### `list_apps`

List running applications with their name, bundle ID or executable, and PID.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

*No parameters.*

**Returns:** `Array of {name, bundleId, pid, isActive, isHidden}.`

### `open_url`

Open a URL in the named browser, the user's default browser, headless Chromium, or the off-screen WebKit view (browser:'webkit'). Background-safe by default.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit`, `safari`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `url` | string | yes | - | Web page URL (routes to browser/CDP/WebKit) |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{success, url, backend, browser?, window?, viewport?, title?, status?}.`

### `quit_app`

Quit a running application cleanly, or forcefully when force:true.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** destructive

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `force` | boolean | no | `false` | Force-terminate if graceful quit is refused |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `{quit, pid, forced?}.`

### `reset_app_state`

Quit an app and wait for exit; when wipeData:true on a sandboxed macOS app, delete its Data container.

**Platforms:** macOS, Windows (unsupported stub), Linux (unsupported stub) | **Backends:** `ax` | **Annotations:** destructive

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `wipeData` | boolean | no | `false` | Destructive: delete the app's sandbox Data container after quitting |

**Returns:** `{quit, wiped, containerPath?}.`

### `unhide_app`

Unhide a hidden application's windows without activating it or stealing focus.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `{hidden, pid}.`

## Browser tabs

### `close_tab`

Close an open browser tab by tabIndex/windowIndex, urlContains, or WebKit profile/page without stealing focus.

**Platforms:** macOS, Windows (unsupported stub), Linux (unsupported stub) | **Backends:** `safari`, `cdp`, `webkit`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser to act on: 'safari', 'chrome', 'webkit', or 'default' |
| `page` | string | no | `main` | WebKit only: page name to close |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: profile name of page to close |
| `tabIndex` | integer | no | - | 0-based tab index within the window |
| `urlContains` | string | no | - | Close the matching tab whose URL contains this substring |
| `windowIndex` | integer | no | - | 0-based window index (optional) |

**Returns:** `{closed, count, backend, browser?, url?}.`

### `list_tabs`

List open browser tabs (Safari, attached Chrome CDP, or off-screen WebKit pages) without activating the browser.

**Platforms:** macOS, Windows (unsupported stub), Linux (unsupported stub) | **Backends:** `safari`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser to inspect: 'safari', 'chrome', 'webkit', or 'default' |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `{backend, browser?, count, tabs: [{windowIndex?, tabIndex?, title, url, active, isAgentWindow?, profile?, page?}]}.`

## Snapshot

### `snapshot`

Capture a compact list of UI elements with stable elementId handles (e1, e2, ...). Auto-routes across WebKit, CDP, Blender, iOS Simulator, and native accessibility.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit`, `blender`, `ios-sim` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `maxDepth` | integer | no | `12` | Maximum tree depth to walk |
| `maxElements` | integer | no | `300` | Maximum elements to return |
| `mode` | string (`interactive` \| `all`) | no | `interactive` | 'interactive' (controls only) or 'all' (every element) |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |
| `windowIndex` | integer | no | - | Optional 0-based window index for native targets |

**Returns:** `{backend, mode, count, root?, url?, title?, elements: [{id, role, label, enabled, frame?}], truncated?}.`

## Inspection

### `find_elements`

Find UI elements matching selector criteria and return compact matches with elementId handles.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `maxResults` | integer | no | `20` | Maximum matches to return |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{backend, count, elements: [{id?, role, label, enabled, frame?}]}.`

### `get_element_attributes`

Return all accessibility attributes of a UI element matched by elementId or selector.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `value` | string | no | - | Element value match |

**Returns:** `Object mapping attribute names to values for the matched element.`

### `get_element_tree`

Return a hierarchical accessibility tree for a native application.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `detail` | string (`lean` \| `full`) | no | `lean` | 'lean' (core attributes) or 'full' (adds description, frame, actions) |
| `maxDepth` | integer | no | `5` | Maximum tree depth |
| `maxElements` | integer | no | `1000` | Maximum nodes to visit |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `windowIndex` | integer | no | - | Optional 0-based window index |

**Returns:** `Hierarchical tree object with role, title, identifier, value, enabled, focused, children.`

### `get_focused_element`

Return the element currently holding the target application's internal keyboard focus.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `{role, label?, value?, frame?, window?}.`

### `wait_for_element`

Poll until a UI element matching the selector appears or timeout expires. Returns {found, elapsed, id?, role?, label?}.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `pollInterval` | number | no | `0.5` | Poll interval in seconds |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `timeout` | number | no | `10` | Timeout in seconds |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{found, elapsed, backend?, id?, role?, label?, message?}.`

## Assertions

### `assert_not_visible`

Poll until no element matches the selector (non-mutating on WebKit so live elementIds stay valid); returns {passed:true} or isError.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `pollInterval` | number | no | `0.5` | Poll interval in seconds |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `timeout` | number | no | `7` | Seconds to wait for absence before failing |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{passed: true, elapsed, backend?} or isError.`

### `assert_value`

Assert an element's value or state (equals, contains, enabled, focused, checked) within timeout seconds; returns {passed:true} or isError with expected vs actual.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `checked` | boolean | no | - | Expected checked/toggled state |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `contains` | string | no | - | Case-insensitive substring expected in value or text |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `enabled` | boolean | no | - | Expected enabled state |
| `equals` | string | no | - | Exact expected value or text |
| `focused` | boolean | no | - | Expected focused state |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `pollInterval` | number | no | `0.5` | Poll interval in seconds |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `timeout` | number | no | `7` | Seconds to poll before failing |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{passed: true, elapsed, actual?, backend?} or isError.`

### `assert_visible`

Poll until an element matching the selector is present; returns {passed:true} or isError on timeout.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `pollInterval` | number | no | `0.5` | Poll interval in seconds |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `timeout` | number | no | `7` | Seconds to poll before failing |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{passed: true, elapsed, backend?, id?, role?, label?} or isError.`

## Input

### `click`

Click an element by elementId, selector, or coordinates across AX, WebKit, CDP, Blender, and iOS Simulator. Background-safe by default.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit`, `blender`, `ios-sim`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `window` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'window' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `timeout` | number | no | `4` | Seconds to retry selector lookup before failing |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |
| `x` | number | no | - | X coordinate (screen points for AX, viewport CSS pixels for WebKit/CDP) |
| `y` | number | no | - | Y coordinate (screen points for AX, viewport CSS pixels for WebKit/CDP) |

**Returns:** `{success, method, backend?, ...}.`

### `double_click`

Double-click an element by elementId, selector, or coordinates across AX, WebKit, and CDP. Background-safe by default.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `window` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'window' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `timeout` | number | no | `4` | Seconds to retry selector lookup before failing |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |
| `x` | number | no | - | X coordinate |
| `y` | number | no | - | Y coordinate |

**Returns:** `{success, method, backend?, ...}.`

### `perform_action`

Perform any native accessibility action exposed by a control (omit action to discover supported actions). Background-safe.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `action` | string | no | - | Platform accessibility action name (e.g. 'AXPress', 'AXIncrement', 'Invoke'). Omit to list supported actions. |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `window` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'window' |
| `timeout` | number | no | `4` | Seconds to retry selector lookup before failing |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `value` | string | no | - | Element value match |

**Returns:** `Discovery: {role, subrole?, value?, actions: [{name, description}]}; Execution: {success, action, method}.`

### `right_click`

Right-click (context menu) an element by elementId, selector, or coordinates. Background-safe by default.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `window` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'window' |
| `timeout` | number | no | `4` | Seconds to retry selector lookup before failing |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `value` | string | no | - | Element value match |
| `x` | number | no | - | X coordinate |
| `y` | number | no | - | Y coordinate |

**Returns:** `{success, method, ...}.`

### `scroll`

Scroll vertically or horizontally (accepts float deltas; negative deltaY scrolls down) at coordinates, on a matched element, or on a WebKit/CDP page. Background-safe by default.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `deltaX` | number | no | `0` | Horizontal scroll amount |
| `deltaY` | number | yes | - | Vertical scroll amount (negative = down, positive = up) |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |
| `x` | number | no | - | X coordinate (required for coordinate-based native AX scroll; optional on web/selector scroll) |
| `y` | number | no | - | Y coordinate (required for coordinate-based native AX scroll; optional on web/selector scroll) |

**Returns:** `{success, method?, scrollX?, scrollY?, backend?}.`

### `scroll_until_visible`

Scroll until a matching element becomes visible within the window or timeout expires. Errors if never visible.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `direction` | string (`down` \| `up`) | no | `down` | Scroll direction |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `maxScrolls` | integer | no | `20` | Maximum scroll iterations |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `window` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'window' |
| `timeout` | number | no | `20` | Overall timeout in seconds |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `value` | string | no | - | Element value match |

**Returns:** `{success, scrolls, frame?}.`

### `send_shortcut`

Send a keyboard shortcut chord to the target application or WebKit page. Background-safe by default.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `webkit`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `key` | string | yes | - | Key name (e.g. 's', 'return', 'escape', 'tab', 'f5') |
| `modifiers` | array<string> | no | - | Modifier keys: 'cmd', 'shift', 'opt'/'alt', 'ctrl' |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{success, method}.`

### `swipe`

Drag or swipe gesture from (startX, startY) to (endX, endY). Replaces legacy drag_drop. Background-safe by default.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `duration` | number | no | `0.3` | Gesture duration in seconds (0-5) |
| `endX` | number | yes | - | End X coordinate |
| `endY` | number | yes | - | End Y coordinate |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `startX` | number | yes | - | Start X coordinate |
| `startY` | number | yes | - | Start Y coordinate |

**Returns:** `{success, method}.`

### `type_text`

Type or set text into a target element (by elementId or selector) or focused input across AX, WebKit, CDP, and iOS Simulator. Replaces by default; pass append:true to keep existing content.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit`, `ios-sim`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `append` | boolean | no | `false` | Keep existing field content and append instead of replacing |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `window` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'window' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `text` | string | yes | - | Text to enter |
| `timeout` | number | no | `4` | Seconds to retry selector lookup before failing |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{success, method, typed?, verified?, backend?}.`

## Windows

### `get_window_bounds`

Get the position and size of an app window, or the viewport size of a WebKit page.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |
| `windowIndex` | integer | no | `0` | 0-based window index |

**Returns:** `{x, y, width, height, viewport?, backend?}.`

### `list_windows`

List windows for a specific app (or all apps when omitted), labeled with accessibility source and index.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `{count, windows: [{index?, title, app, pid, bounds, minimized?, source?}], note?}.`

### `minimize_window`

Minimize an application window.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `windowIndex` | integer | no | `0` | 0-based window index |

**Returns:** `{success, minimized: true}.`

### `restore_window`

Restore a minimized application window.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `windowIndex` | integer | no | `0` | 0-based window index |

**Returns:** `{success, minimized: false}.`

### `set_window_bounds`

Move (x+y) and/or resize (width+height) an app window or WebKit viewport. Rejects partial single-axis updates on native windows.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `webkit`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | Window or viewport height (must pair with width on native AX) |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `width` | number | no | - | Window or viewport width (must pair with height on native AX) |
| `windowIndex` | integer | no | `0` | 0-based window index |
| `x` | number | no | - | Window X position (must pair with y) |
| `y` | number | no | - | Window Y position (must pair with x) |

**Returns:** `{success, bounds?, viewport?, backend?}.`

## Screenshots & video

### `screenshot_element`

Capture a screenshot cropped to a UI element matched by elementId or selector. Supports outputPath.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `format` | string (`jpeg` \| `png`) | no | `jpeg` | Image encoding format |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `maxLongestSide` | integer | no | `1280` | Cap the longest image side in pixels preserving aspect ratio |
| `outputPath` | string | no | - | Optional file path to write the image to disk and return metadata instead of inline base64 |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `quality` | number | no | `0.75` | JPEG quality 0.0-1.0 (ignored for PNG) |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `Image content block (or {path, width, height, bytes, format, backend?} when outputPath is set).`

### `screenshot_screen`

Capture a screenshot of an entire display. Supports outputPath.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `format` | string (`jpeg` \| `png`) | no | `jpeg` | Image encoding format |
| `maxLongestSide` | integer | no | `1280` | Cap the longest image side in pixels preserving aspect ratio |
| `outputPath` | string | no | - | Optional file path to write the image to disk and return metadata instead of inline base64 |
| `quality` | number | no | `0.75` | JPEG quality 0.0-1.0 (ignored for PNG) |
| `screenIndex` | integer | no | `0` | 0-based display index (0 = main display) |

**Returns:** `Image content block (or {path, width, height, bytes, format} when outputPath is set).`

### `screenshot_window`

Capture a window or web page screenshot in the background (JPEG by default). Supports fullPage:true on WebKit/CDP and outputPath for zero-base64 file output.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `format` | string (`jpeg` \| `png`) | no | `jpeg` | Image encoding format |
| `fullPage` | boolean | no | `false` | WebKit/CDP: capture the entire scrollable page height instead of only the viewport |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `maxLongestSide` | integer | no | `1280` | Cap the longest image side in pixels preserving aspect ratio |
| `outputPath` | string | no | - | Optional file path to write the image to disk and return metadata instead of inline base64 |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `quality` | number | no | `0.75` | JPEG quality 0.0-1.0 (ignored for PNG) |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |
| `windowIndex` | integer | no | - | 0-based AX window index |
| `windowTitle` | string | no | - | Specific window title to capture |

**Returns:** `Image content block (or {path, width, height, bytes, format, backend?} when outputPath is set).`

### `start_recording`

Start recording a window to an H.264 .mov file in the background (macOS 15+).

**Platforms:** macOS, Windows (unsupported stub), Linux (unsupported stub) | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `maxSeconds` | number | no | `600` | Automatic stop limit in seconds (default 600, max 3600) |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `windowTitle` | string | no | - | Specific window title to record |

**Returns:** `{recording: true, path, maxSeconds}.`

### `stop_recording`

Stop the active window recording and finalize the .mov file (macOS 15+).

**Platforms:** macOS, Windows (unsupported stub), Linux (unsupported stub) | **Backends:** `ax`

*No parameters.*

**Returns:** `{path, seconds}.`

## Menus

### `get_menu_structure`

Return an application's menu bar hierarchy.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `maxDepth` | integer | no | `3` | Maximum menu nesting depth |
| `maxItems` | integer | no | `250` | Maximum menu nodes to return |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `Menu hierarchy JSON object.`

### `navigate_menu`

Click a menu item by path (e.g. ['File', 'Save']) by reading the AX menu tree in the background. Fails on disabled items.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `foreground` | boolean | no | `false` | When true, allow activating the app and using global HID input (refused while Focus Guard is on) |
| `menuPath` | array<string> | yes | - | Ordered menu item labels |
| `pid` | integer | no | - | Numeric process ID alias for app |

**Returns:** `{success, path, method}.`

## Clipboard

### `get_clipboard`

Read the system clipboard's plain-text content.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

*No parameters.*

**Returns:** `{text}.`

### `set_clipboard`

Replace the system clipboard's plain-text content (overwrites shared user clipboard).

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** destructive

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `text` | string | yes | - | Plain text to place on the clipboard |

**Returns:** `{success: true}.`

## Flows

### `list_flows`

List saved flow names available for run_saved_flow.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

*No parameters.*

**Returns:** `{flows: [string], count}.`

### `run_saved_flow`

Load a saved flow by name and execute it through run_steps.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `includeNestedMedia` | boolean | no | `false` | Keep nested base64 media payloads in step results |
| `name` | string | yes | - | Saved flow name |
| `stopOnError` | boolean | no | `true` | Abort at the first failing step |

**Returns:** `{ran, failedAt?, results}.`

### `run_steps`

Run an ordered list of {tool, args} steps in one call with response-size budgeting.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `includeNestedMedia` | boolean | no | `false` | Keep nested base64 media payloads in step results |
| `steps` | array<object> | yes | - | Ordered step objects: {tool, args} |
| `stopOnError` | boolean | no | `true` | Abort at the first failing step |

**Returns:** `{ran, failedAt?, results: [{tool, isError, result, notices?}]}.`

### `save_flow`

Persist a named flow ({tool, args} step list) to disk for replay via run_saved_flow.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `name` | string | yes | - | Flow name |
| `steps` | array<object> | yes | - | Ordered step objects: {tool, args} |

**Returns:** `{saved: true, name, steps}.`

## System

### `check_permissions`

Check OS automation permissions (Accessibility and Screen Recording on macOS; display/capture backends on Linux/Windows).

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

*No parameters.*

**Returns:** `{allGranted, accessibility, screenRecording, instructions?, ...}.`

## Routing

### `inspect_capabilities`

Probe a target (bundle ID, app name, PID, URL, browser, or simulator UDID) and return the backend AgentController will select.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `target` | string | no | - | Alias of app/url/udid |
| `udid` | string | no | - | iOS simulator UDID or 'booted' |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |

**Returns:** `{target, backend, fallback, reason, endpoint?, protocol?, pid?, headless, ask?, candidates?}.`

### `run_app_code`

Execute JavaScript on a WebKit/CDP page (supports return and top-level await, full error stacks, output caps, per-origin consent) or Python (bpy) in Blender.

**Platforms:** macOS, Windows, Linux | **Backends:** `cdp`, `webkit`, `blender`

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `code` | string | yes | - | JavaScript (WebKit/CDP) or Python (Blender) snippet to execute |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `consent` | boolean | no | `false` | Grant execution consent for this backend/origin (persisted per origin) |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `maxOutputBytes` | integer | no | `32768` | Maximum serialized result bytes before truncation |
| `outputPath` | string | no | - | Optional file path to write large result payloads to disk |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `target` | string | no | - | Alias of app/url |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{backend, result, truncated?, path?}.`

## Text extraction

### `read_all_text`

Read visible text from an app window or web page with a unified {text, items, count, backend} payload.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `maxResults` | integer | no | `200` | Maximum text items to collect |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Native AX/UIA role filter (default 'AXStaticText' on macOS) |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |
| `windowIndex` | integer | no | - | Optional 0-based window index for native targets |

**Returns:** `{text, items, count, backend}.`

### `read_text`

Read the text or value of a single element matched by elementId or selector across AX, WebKit, and CDP.

**Platforms:** macOS, Windows, Linux | **Backends:** `ax`, `cdp`, `webkit` | **Annotations:** read-only

| Parameter | Type | Required | Default | Description |
|---|---|---|---|---|
| `allowFile` | boolean | no | `false` | WebKit only: allow loading file: or data: URLs for this call |
| `app` | string | no | - | Target bundle ID, app name, PID string, URL, or simulator UDID |
| `browser` | string | no | - | Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default' |
| `colorScheme` | string (`light` \| `dark` \| `system`) | no | `light` | WebKit only: prefers-color-scheme |
| `description` | string | no | - | Exact description/aria-label match |
| `descriptionContains` | string | no | - | Case-insensitive substring match on description |
| `deviceScaleFactor` | number | no | `2` | WebKit only: device pixel ratio (0.5-5) |
| `elementId` | string | no | - | Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted |
| `headless` | boolean | no | `false` | When true with a URL, run in an isolated headless Chromium instead of the user's browser |
| `height` | number | no | - | WebKit only: viewport height in CSS pixels (1-8000) |
| `identifier` | string | no | - | Accessibility identifier or DOM id/data-testid |
| `includeMenus` | boolean | no | `false` | Include menu bar items in app-scoped AX searches |
| `index` | integer | no | - | 0-based index when multiple elements match (default 0) |
| `labelContains` | string | no | - | Case-insensitive substring match across title, description, help, and value |
| `page` | string | no | `main` | WebKit only: named page within the profile |
| `pid` | integer | no | - | Numeric process ID alias for app |
| `profile` | string | no | `default` | WebKit only: persistent cookie/storage profile name |
| `reload` | boolean | no | `false` | WebKit only: force reload even when already on the URL |
| `role` | string | no | - | Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField') |
| `scope` | string (`window` \| `app`) | no | `app` | Search scope: 'window' (focused window) or 'app' (all windows). Default 'app' |
| `settleMs` | number | no | `300` | WebKit only: extra milliseconds to wait after load |
| `title` | string | no | - | Exact title match |
| `titleContains` | string | no | - | Case-insensitive substring match on title |
| `url` | string | no | - | Web page URL (routes to browser/CDP/WebKit) |
| `value` | string | no | - | Element value match |
| `width` | number | no | - | WebKit only: viewport width in CSS pixels (1-8000) |

**Returns:** `{text, backend}.`
