import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer
import ScreenCapture

struct WindowTools {
    /// Validate and parse `x`/`y` and `width`/`height` for `set_window_bounds`.
    /// Rejects single-axis partial updates (`x` without `y`, `width` without `height`) and
    /// empty calls instead of silently reporting `{success: true}`.
    static func parseBoundsUpdate(_ args: JSONValue?) throws -> (position: CGPoint?, size: CGSize?) {
        let x = args?["x"]?.doubleValue
        let y = args?["y"]?.doubleValue
        let w = args?["width"]?.doubleValue
        let h = args?["height"]?.doubleValue

        if (x != nil) != (y != nil) {
            throw ToolError.invalidParameter("set_window_bounds requires both x and y when setting position")
        }
        if (w != nil) != (h != nil) {
            throw ToolError.invalidParameter("set_window_bounds requires both width and height when setting size")
        }
        if let w, let h, (w <= 0 || h <= 0) {
            throw ToolError.invalidParameter("width and height must be positive numbers")
        }
        let position: CGPoint? = (x != nil && y != nil) ? CGPoint(x: x!, y: y!) : nil
        let size: CGSize? = (w != nil && h != nil) ? CGSize(width: w!, height: h!) : nil
        guard position != nil || size != nil else {
            throw ToolError.missingParameter("position (x, y) and/or size (width, height)")
        }
        return (position, size)
    }

    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "list_windows",
            description: "List windows for a specific app/pid, or all windows when omitted, including bounds, source, and minimized/fullscreen state.",
            inputSchema: ToolSchemas.object(ToolSchemas.appAndPID),
            handler: { args in
                let pid: pid_t?
                do {
                    pid = try (args ?? .object([:])).resolveExplicitPID()
                } catch {
                    return ToolResult.error(error.localizedDescription)
                }
                let windows = await WindowManager.listWindows(pid: pid)
                let items: [JSONValue] = windows.map { w in
                    var fields: [String: JSONValue] = [
                        "title": .string(w.title),
                        "app": .string(w.appName),
                        "bundleId": .string(w.appBundleId ?? ""),
                        "pid": .int(Int(w.pid)),
                        "source": .string(w.source.name),
                        "bounds": .object([
                            "x": .double(w.bounds.origin.x),
                            "y": .double(w.bounds.origin.y),
                            "width": .double(w.bounds.width),
                            "height": .double(w.bounds.height),
                        ]),
                        "isMinimized": .bool(w.isMinimized),
                        "isFullScreen": .bool(w.isFullScreen),
                    ]
                    if let index = w.source.index { fields["index"] = .int(index) }
                    return .object(fields)
                }
                var payload: [String: JSONValue] = [
                    "count": .int(items.count),
                    "windows": .array(items),
                ]
                if windows.contains(where: { $0.source.index == nil }) {
                    payload["note"] = .string("Some windows are listed without an `index`: macOS omits windows on an INACTIVE Space (and apps that have never been frontmost) from the accessibility window list, so they were recovered from the focused-window attribute or the window server. They are real (screenshot_window with `windowTitle` reaches them), but windowIndex, set_window_bounds, minimize_window, and restore_window cannot. An app that did not answer accessibility requests within \(Int(WindowManager.perAppDeadline))s is listed the same way.")
                }
                return ToolResult.json(.object(payload))
            }
        ))

        registry.register(.init(
            name: "get_window_bounds",
            description: "Get the position and size of an application window (or WebKit viewport).",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "windowIndex": .object(["type": .string("integer"), "description": .string("0-based window index (default 0)"), "default": .int(0)]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let requested = args?["windowIndex"]?.intValue
                let index: Int
                if case .index(let target) = await SafariWindows.boundsTarget(pid: pid, requestedIndex: requested) {
                    index = target
                } else {
                    index = requested ?? 0
                }
                let bounds = await AXExecutor.app(pid).run { WindowManager.getWindowBounds(pid: pid, windowIndex: index) }
                guard let b = bounds else {
                    return ToolResult.error("Window not found")
                }
                return ToolResult.json(.object([
                    "x": .double(b.origin.x),
                    "y": .double(b.origin.y),
                    "width": .double(b.width),
                    "height": .double(b.height),
                ]))
            }
        ))

        registry.register(.init(
            name: "set_window_bounds",
            description: "Set an application window's position (x, y) and/or size (width, height), or resize a WebKit viewport. Rejects partial single-axis updates.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "windowIndex": .object(["type": .string("integer"), "description": .string("0-based window index (default 0)"), "default": .int(0)]),
                    "x": .object(["type": .string("number"), "description": .string("Window X origin (requires y)")]),
                    "y": .object(["type": .string("number"), "description": .string("Window Y origin (requires x)")]),
                    "width": .object(["type": .string("number"), "description": .string("Window width (requires height on AX)")]),
                    "height": .object(["type": .string("number"), "description": .string("Window height (requires width on AX)")]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let (pos, sz) = try parseBoundsUpdate(args)
                let requested = args?["windowIndex"]?.intValue
                let index: Int
                switch await SafariWindows.boundsTarget(pid: pid, requestedIndex: requested) {
                case .passthrough: index = requested ?? 0
                case .index(let target): index = target
                case .blocked(let message): return ToolResult.error(message)
                }
                let success = await AXExecutor.app(pid).run {
                    WindowManager.setWindowBounds(pid: pid, windowIndex: index, position: pos, size: sz)
                }
                if success { await ShareableContentCache.shared.invalidate() }
                return ToolResult.action(success: success, method: "accessibility")
            }
        ))

        registry.register(.init(
            name: "minimize_window",
            description: "Minimize an application window to the Dock.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "windowIndex": .object(["type": .string("integer"), "description": .string("0-based window index (default 0)"), "default": .int(0)]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let index = args?["windowIndex"]?.intValue ?? 0
                let success = await AXExecutor.app(pid).run { WindowManager.minimize(pid: pid, windowIndex: index) }
                if success { await ShareableContentCache.shared.invalidate() }
                return ToolResult.action(success: success, method: "accessibility")
            }
        ))

        registry.register(.init(
            name: "restore_window",
            description: "Restore a minimized application window from the Dock.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "windowIndex": .object(["type": .string("integer"), "description": .string("0-based window index (default 0)"), "default": .int(0)]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let index = args?["windowIndex"]?.intValue ?? 0
                let success = await AXExecutor.app(pid).run { WindowManager.restore(pid: pid, windowIndex: index) }
                if success { await ShareableContentCache.shared.invalidate() }
                return ToolResult.action(success: success, method: "accessibility")
            }
        ))
    }
}
