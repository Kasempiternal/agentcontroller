import ApplicationServices
import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer

struct ScrollTools {
    /// Termination rule for the scroll_until_visible loop.
    static func canScrollAgain(scrolls: Int, maxScrolls: Int, now: Date, deadline: Date) -> Bool {
        scrolls < maxScrolls && now < deadline
    }

    /// Parse numeric scroll deltas (accepting floats like `-3.5` as well as ints).
    /// Clamps to `Int32.min...Int32.max` before conversion so huge finite doubles like `1e300`
    /// never trap `Int64`/`Int32`. Non-zero sub-unit floats clamp away from zero.
    static func parseDelta(_ value: JSONValue?) -> Int32? {
        guard let raw = value?.doubleValue, raw.isFinite else { return nil }
        if raw == 0 { return 0 }
        let clamped = min(max(raw.rounded(), Double(Int32.min)), Double(Int32.max))
        if clamped == 0 { return raw > 0 ? 1 : -1 }
        return Int32(clamped)
    }

    static func parseDirection(_ args: JSONValue?) throws -> String {
        guard let raw = args?["direction"]?.stringValue else { return "down" }
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lowered == "down" || lowered == "up" else {
            throw ToolError.invalidParameter("direction must be 'down' or 'up', got '\(raw)'")
        }
        return lowered
    }

    enum Visibility: Sendable {
        case visible
        case offscreen(center: CGPoint?)
        case notFound(center: CGPoint?)

        var center: CGPoint? {
            switch self {
            case .visible: return nil
            case .offscreen(let c), .notFound(let c): return c
            }
        }
    }

    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "scroll",
            description: "Scroll a window, web page, or target element (negative deltaY scrolls down, positive up). Accepts float deltas and optional x/y or elementId/selector.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.elementIdProperty,
                ToolSchemas.coordinates,
                ToolSchemas.foregroundProperty,
                [
                    "deltaX": .object(["type": .string("number"), "description": .string("Horizontal scroll delta (default 0)"), "default": .int(0)]),
                    "deltaY": .object(["type": .string("number"), "description": .string("Vertical scroll delta (negative scrolls down, positive scrolls up)")]),
                ]
            )), required: ["deltaY"]),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                guard let deltaY = parseDelta(args?["deltaY"]) else {
                    throw ToolError.missingParameter("deltaY")
                }
                let deltaX = parseDelta(args?["deltaX"]) ?? 0
                let foreground = args?["foreground"]?.boolValue ?? false

                let point: CGPoint
                if let x = args?["x"]?.doubleValue, let y = args?["y"]?.doubleValue {
                    point = CGPoint(x: x, y: y)
                } else {
                    // Resolve scroll origin from elementId/selector if given, else focused window center.
                    let handleId = args?["elementId"]?.stringValue
                    let criteria = AXElementSearchCriteria(from: args, maxResults: 1)
                    var handleEl: AXElement?
                    if let handleId {
                        switch await HandleRegistry.shared.lookupAX(handleId, expectedPID: pid) {
                        case .live(let el): handleEl = el
                        case .busy: return InteractionTools.busyHandleError(handleId)
                        case .stale:
                            if !criteria.hasAnyMatcher { return InteractionTools.staleHandleError(handleId) }
                        }
                    }
                    let resolvedHandle = handleEl
                    let center: CGPoint? = await AXExecutor.app(pid).run {
                        if let el = resolvedHandle, let f = el.frame {
                            return CGPoint(x: f.midX, y: f.midY)
                        }
                        if criteria.hasAnyMatcher {
                            let root = SearchScope.root(pid: pid, args: args, defaultScope: "window")
                            if let f = AXElementSearch.find(root: root, criteria: criteria).first?.element.frame {
                                return CGPoint(x: f.midX, y: f.midY)
                            }
                        }
                        let app = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
                        let window = SafariWindows.agentStandIn(of: app, pid: pid) ?? app.focusedWindow ?? app.windows.first
                        return window?.frame.map { CGPoint(x: $0.midX, y: $0.midY) }
                    }
                    guard let center else {
                        return ToolResult.error("Cannot scroll: no x/y coordinates given and no target element or window frame was found.")
                    }
                    point = center
                }

                return try await InteractionTools.coordinateInput(pid: pid, x: point.x, y: point.y, foreground: foreground) { target, pt in
                    InputSimulator.scroll(at: pt, deltaX: deltaX, deltaY: deltaY, pid: target)
                }
            }
        ))

        registry.register(.init(
            name: "swipe",
            description: "Drag or swipe from (startX, startY) to (endX, endY) over duration seconds (replaces drag_drop).",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.foregroundProperty,
                [
                    "startX": .object(["type": .string("number"), "description": .string("Start X coordinate")]),
                    "startY": .object(["type": .string("number"), "description": .string("Start Y coordinate")]),
                    "endX": .object(["type": .string("number"), "description": .string("End X coordinate")]),
                    "endY": .object(["type": .string("number"), "description": .string("End Y coordinate")]),
                    "duration": .object(["type": .string("number"), "description": .string("Gesture duration in seconds (default 0.3, clamped 0-5)"), "default": .double(0.3)]),
                ]
            ), required: ["startX", "startY", "endX", "endY"]),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                guard let sx = args?["startX"]?.doubleValue,
                      let sy = args?["startY"]?.doubleValue,
                      let ex = args?["endX"]?.doubleValue,
                      let ey = args?["endY"]?.doubleValue else {
                    throw ToolError.missingParameter("startX, startY, endX, endY")
                }
                let duration = InputSimulator.clampedGestureDuration(args?["duration"]?.doubleValue ?? 0.3)
                let foreground = args?["foreground"]?.boolValue ?? false

                return try await InteractionTools.dragInput(
                    pid: pid,
                    from: CGPoint(x: sx, y: sy),
                    to: CGPoint(x: ex, y: ey),
                    duration: duration,
                    foreground: foreground
                )
            }
        ))

        registry.register(.init(
            name: "scroll_until_visible",
            description: "Scroll until an element matching the selector is visible (prefers AXScrollToVisible, falls back to wheel scrolls).",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.foregroundProperty,
                [
                    "direction": .object([
                        "type": .string("string"),
                        "enum": .array([.string("down"), .string("up")]),
                        "default": .string("down"),
                        "description": .string("Scroll direction (default 'down')"),
                    ]),
                    "maxScrolls": .object(["type": .string("integer"), "description": .string("Maximum scroll attempts (default 20)"), "default": .int(20)]),
                    "timeout": .object(["type": .string("number"), "description": .string("Overall timeout in seconds (default 20)"), "default": .int(20)]),
                    "scope": SelectorSchema.scopeProperty(default: "window"),
                ]
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let direction = try parseDirection(args)
                try SearchScope.validate(args)
                let maxScrolls = max(0, args?["maxScrolls"]?.intValue ?? 20)
                let timeout = args?["timeout"]?.doubleValue ?? 20.0
                let criteria = AXElementSearchCriteria(from: args, maxResults: 1)
                let foreground = args?["foreground"]?.boolValue ?? false
                let scope = args?["scope"]?.stringValue?.lowercased() ?? "window"

                let deadline = Date().addingTimeInterval(timeout)
                let deltaY: Int32 = (direction == "up") ? 60 : -60

                var scrolls = 0
                var last: Visibility = .notFound(center: nil)
                while true {
                    try Task.checkCancellation()
                    last = await AXExecutor.app(pid).run { () -> Visibility in
                        let appElement = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
                        let window = SafariWindows.agentStandIn(of: appElement, pid: pid) ?? appElement.focusedWindow
                        let winFrame = (window ?? appElement.windows.first)?.frame
                        let center = winFrame.map { CGPoint(x: $0.midX, y: $0.midY) }
                        let root: AXElement = (scope == "app") ? appElement : (window ?? appElement)
                        guard let r = AXElementSearch.find(root: root, criteria: criteria).first else {
                            return .notFound(center: center)
                        }
                        let element = r.element
                        if element.performAction("AXScrollToVisible") { return .visible }
                        if let ef = element.frame, let wf = winFrame, wf.contains(CGPoint(x: ef.midX, y: ef.midY)) {
                            return .visible
                        }
                        return .offscreen(center: center)
                    }
                    if case .visible = last {
                        return ToolResult.action(success: true, method: "accessibility", extra: [
                            "found": .bool(true), "scrolls": .int(scrolls), "activated": .bool(foreground),
                        ])
                    }
                    guard canScrollAgain(scrolls: scrolls, maxScrolls: maxScrolls, now: Date(), deadline: deadline) else { break }
                    guard let center = last.center else {
                        return ToolResult.error("Cannot scroll: the app exposes no window frame to aim the scroll wheel at. Target: \(InteractionTools.describe(args))")
                    }
                    if case .refused(let error) = try await InteractionTools.deliver(pid: pid, foreground: foreground, {
                        InputSimulator.scroll(at: center, deltaY: deltaY, pid: $0)
                    }) {
                        return error
                    }
                    scrolls += 1
                    try await AXExecutor.pause(0.15)
                }

                let limits = "after \(scrolls) scroll(s) (maxScrolls=\(maxScrolls), timeout=\(timeout)s)"
                if case .offscreen = last {
                    return ToolResult.error("The element exists but stayed outside the window \(limits): \(InteractionTools.describe(args)). Try a larger maxScrolls, direction:'\(direction == "up" ? "down" : "up")', or scope:'app'.")
                }
                return ToolResult.error("Element never became visible \(limits): \(InteractionTools.describe(args))")
            }
        ))
    }
}
