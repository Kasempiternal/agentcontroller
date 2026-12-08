import Foundation
import MCPServer
import AccessibilityEngine

extension AXElementSearchCriteria {
    /// Build search criteria from a tool-handler `args` object. Honors all matcher
    /// fields plus `maxResults` and an optional `index`/`nth` (0-based) to disambiguate
    /// several identical controls. Callers pass a single max (usually 1 for interaction
    /// tools, 20 for inspection tools).
    init(from args: JSONValue?, maxResults: Int) {
        self.init(
            role: args?["role"]?.stringValue,
            title: args?["title"]?.stringValue,
            titleContains: args?["titleContains"]?.stringValue,
            identifier: args?["identifier"]?.stringValue,
            value: args?["value"]?.stringValue,
            description: args?["description"]?.stringValue,
            descriptionContains: args?["descriptionContains"]?.stringValue,
            labelContains: args?["labelContains"]?.stringValue,
            maxResults: maxResults,
            includeMenus: args?["includeMenus"]?.boolValue ?? false
        )
        // `index` is a property on the criteria struct (AccessibilityEngine). When set,
        // the search returns the Nth match instead of the first.
        if let n = args?["index"]?.intValue ?? args?["nth"]?.intValue {
            self.index = n
        }
    }
}

/// Shared JSON-Schema fragments so every tool advertises the SAME selector vocabulary to
/// the agent (previously `labelContains`/`descriptionContains` worked in the engine but
/// were hidden from most tools' inputSchema). Spread these into a tool's `properties`.
public enum SelectorSchema {
    /// The full set of element-matcher properties matching `contracts/desktop-tools.json`.
    public static var properties: [String: JSONValue] {
        [
            "role": .object(["type": .string("string"), "description": .string("Accessibility or ARIA role (e.g. 'AXButton', 'button', 'AXTextField')")]),
            "title": .object(["type": .string("string"), "description": .string("Exact title match")]),
            "titleContains": .object(["type": .string("string"), "description": .string("Case-insensitive substring match on title")]),
            "identifier": .object(["type": .string("string"), "description": .string("Accessibility identifier or DOM id/data-testid")]),
            "value": .object(["type": .string("string"), "description": .string("Element value match")]),
            "description": .object(["type": .string("string"), "description": .string("Exact description/aria-label match")]),
            "descriptionContains": .object(["type": .string("string"), "description": .string("Case-insensitive substring match on description")]),
            "labelContains": .object(["type": .string("string"), "description": .string("Case-insensitive substring match across title, description, help, and value")]),
            "index": .object(["type": .string("integer"), "description": .string("0-based index when multiple elements match (default 0)")]),
            "includeMenus": .object(["type": .string("boolean"), "description": .string("Include menu bar items in app-scoped AX searches"), "default": .bool(false)]),
        ]
    }

    /// Merge the selector properties into an existing properties dictionary.
    public static func merged(into base: [String: JSONValue]) -> [String: JSONValue] {
        var out = base
        for (key, value) in properties { out[key] = value }
        return out
    }

    /// Schema fragment for the shared `scope` param.
    public static func scopeProperty(default def: String) -> JSONValue {
        .object([
            "type": .string("string"),
            "enum": .array([.string("window"), .string("app")]),
            "default": .string(def),
            "description": .string("Search scope: 'window' (focused window) or 'app' (all windows). Default '\(def)'"),
        ])
    }
}

/// Shared scope handling for every tool that searches the AX tree.
enum SearchScope {
    /// Fail-closed validation for `scope` enum parameter ('window' or 'app').
    static func validate(_ args: JSONValue?) throws {
        guard let raw = args?["scope"]?.stringValue else { return }
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lowered == "window" || lowered == "app" else {
            throw ToolError.invalidParameter("scope must be 'window' or 'app', got '\(raw)'")
        }
    }

    /// Fail-closed validation for snapshot `mode` enum parameter ('interactive' or 'all').
    static func parseSnapshotMode(_ args: JSONValue?) throws -> Bool {
        guard let raw = args?["mode"]?.stringValue else { return true }
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lowered {
        case "interactive": return true
        case "all": return false
        default:
            throw ToolError.invalidParameter("mode must be 'interactive' or 'all', got '\(raw)'")
        }
    }

    static func root(pid: pid_t, args: JSONValue?, defaultScope: String) -> AXElement {
        let appElement = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
        let scope = args?["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? defaultScope
        if let standIn = SafariWindows.agentStandIn(of: appElement, pid: pid) { return standIn }
        if scope == "app" { return appElement }
        return appElement.focusedWindow ?? appElement
    }
}

/// Background (PID-targeted) pointer events route by location INSIDE the target app — a
/// point outside every window of that app is silently dropped by its event handling,
/// while the tool would otherwise report success. This pre-checks the point against the
/// app's AX window frames and returns a warning string for the result payload.
/// Transient surfaces (open menus, popovers) may not appear under kAXWindows, so an
/// outside point is a WARNING, not an error.
func offTargetWarning(pid: pid_t, x: Double, y: Double) async -> String? {
    let point = CGPoint(x: x, y: y)
    let inside = await AXExecutor.app(pid).run { () -> Bool in
        let app = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
        return app.windows.contains { $0.frame?.contains(point) == true }
    }
    if inside { return nil }
    return "Point (\(Int(x)), \(Int(y))) is outside every window of the target app — the PID-targeted event was delivered but likely hit nothing. Check frames with list_windows (ignore this if the target is an open menu/popover)."
}
