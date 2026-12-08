import ApplicationServices
import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer

struct InteractionTools {
    static let defaultFindTimeout: Double = 4.0

    enum ResolvedTarget {
        case handle(AXElement)
        case found(AXElement, role: String, path: String)
        case foundAfterStaleHandle(AXElement, role: String, path: String)
        case staleHandleNoFallback(id: String)
        case busyHandle(id: String)
        case none
    }

    struct ResolvedElement {
        let element: AXElement
        let searchRole: String?
        let staleHandle: Bool
        let target: ResolvedTarget
    }

    enum ResolutionResult {
        case resolved(ResolvedElement)
        case error(JSONValue)
    }

    static func staleHandleError(_ id: String) -> JSONValue {
        ToolResult.error("elementId '\(id)' is stale: the app's UI changed since that snapshot and no fallback selectors were given. Re-run snapshot and use a fresh id (or add role/labelContains selectors so the tool can re-find the element itself).")
    }

    static func busyHandleError(_ id: String) -> JSONValue {
        ToolResult.error("elementId '\(id)' could not be checked: the app is not answering accessibility reads right now (busy or hung). Retry in a moment, and re-snapshot only if this keeps happening.")
    }

    static func noteActed(on target: ResolvedTarget, args: JSONValue?) async {
        guard case .handle = target, let id = args?["elementId"]?.stringValue else { return }
        await HandleRegistry.shared.noteActedAX(id)
    }

    static func describe(_ args: JSONValue?) -> String {
        var parts: [String] = []
        for key in ["role", "title", "titleContains", "identifier", "value", "description", "descriptionContains", "labelContains"] {
            if let v = args?[key]?.stringValue { parts.append("\(key)='\(v)'") }
        }
        if let n = args?["index"]?.intValue ?? args?["nth"]?.intValue { parts.append("index=\(n)") }
        return parts.isEmpty ? "(no matchers given)" : parts.joined(separator: " ")
    }

    static func searchRoot(pid: pid_t, args: JSONValue?) -> AXElement {
        SearchScope.root(pid: pid, args: args, defaultScope: "window")
    }

    /// Resolve a target element by `elementId` (enforcing `expectedPID: pid`) or selector BFS.
    static func resolveTarget(pid: pid_t, args: JSONValue?, timeout: Double) async throws -> ResolvedTarget {
        var usedStaleHandle = false
        if let handleId = args?["elementId"]?.stringValue {
            switch await HandleRegistry.shared.lookupAX(handleId, expectedPID: pid) {
            case .live(let element): return .handle(element)
            case .busy: return .busyHandle(id: handleId)
            case .stale: usedStaleHandle = true
            }
        }

        let criteria = AXElementSearchCriteria(from: args, maxResults: 1)
        if usedStaleHandle && !criteria.hasAnyMatcher {
            return .staleHandleNoFallback(id: args?["elementId"]?.stringValue ?? "?")
        }
        var deadline = Date().addingTimeInterval(max(0, timeout))
        var firstPass = true
        repeat {
            try Task.checkCancellation()
            let outcome = await AXExecutor.app(pid).run { () -> (hit: (AXElement, String, String)?, probe: AXSearchProbe) in
                let root = searchRoot(pid: pid, args: args)
                let (results, probe) = AXElementSearch.findProbing(root: root, criteria: criteria)
                guard let r = results.first else { return (nil, probe) }
                return ((r.element, r.element.role ?? "element", r.path), probe)
            }
            if let (element, role, path) = outcome.hit {
                return usedStaleHandle
                    ? .foundAfterStaleHandle(element, role: role, path: path)
                    : .found(element, role: role, path: path)
            }
            if firstPass && searchIsHopeless(outcome.probe) {
                deadline = min(deadline, Date().addingTimeInterval(hopelessGraceSeconds))
            }
            firstPass = false
            if Date() >= deadline { break }
            try await AXExecutor.pause(0.15)
        } while Date() < deadline

        return .none
    }

    /// Single-exit element resolution helper returning either the matched element or an error response.
    static func resolveOrError(pid: pid_t, args: JSONValue?) async throws -> ResolutionResult {
        try SearchScope.validate(args)
        let timeout = args?["timeout"]?.doubleValue ?? defaultFindTimeout
        let target = try await resolveTarget(pid: pid, args: args, timeout: timeout)
        switch target {
        case .none:
            return .error(ToolResult.error("No element matched selector: \(describe(args))"))
        case .staleHandleNoFallback(let id):
            return .error(staleHandleError(id))
        case .busyHandle(let id):
            return .error(busyHandleError(id))
        case .handle(let e):
            return .resolved(ResolvedElement(element: e, searchRole: nil, staleHandle: false, target: target))
        case .found(let e, let r, _):
            return .resolved(ResolvedElement(element: e, searchRole: r, staleHandle: false, target: target))
        case .foundAfterStaleHandle(let e, let r, _):
            return .resolved(ResolvedElement(element: e, searchRole: r, staleHandle: true, target: target))
        }
    }

    static let hopelessGraceSeconds: Double = 0.45
    static let hopelessMinNodesVisited = 50

    static func searchIsHopeless(_ probe: AXSearchProbe) -> Bool {
        probe.nodesVisited >= hopelessMinNodesVisited && probe.oneAway == 0
    }

    static func commit(_ element: AXElement) -> Bool {
        guard element.subrole == "AXSearchField" else { return false }
        _ = element.setAttribute(kAXFocusedAttribute, value: kCFBooleanTrue)
        return element.actionNames.contains(kAXConfirmAction) && element.confirm()
    }

    enum AXSetOutcome: Sendable {
        case set(committed: Bool)
        case fallback(role: String)
    }

    static let valueSettableRoles: Set<String> = ["AXTextField", "AXTextArea"]

    /// Whether `type_text` should attempt direct AX value overwrite (`kAXValueAttribute`).
    /// Must NEVER run when `append == true`, because `kAXValueAttribute` replaces the whole field.
    static func shouldAttemptAXValueReplace(append: Bool) -> Bool {
        !append
    }

    static func setValueViaAX(pid: pid_t, element e: AXElement, text: String) async throws -> AXSetOutcome {
        enum First: Sendable {
            case landed(committed: Bool)
            case pending(role: String)
            case rejected(role: String)
        }
        let lane = AXExecutor.app(pid)
        let first: First = await lane.run {
            let role = e.role ?? ""
            guard valueSettableRoles.contains(role), e.setAttribute(kAXValueAttribute, value: text as CFString) else {
                return .rejected(role: role)
            }
            return e.stringValue == text ? .landed(committed: commit(e)) : .pending(role: role)
        }
        switch first {
        case .landed(let committed):
            return .set(committed: committed)
        case .rejected(let role):
            return .fallback(role: role)
        case .pending(let role):
            try await AXExecutor.pause(0.05)
            return await lane.run { e.stringValue == text ? .set(committed: commit(e)) : .fallback(role: role) }
        }
    }

    static let clearableRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox"]

    enum ClearDecision: Equatable, Sendable {
        case notRequested
        case clear
        case skipped(reason: String)
    }

    static func clearDecision(append: Bool, role: String?, focusConfirmed: Bool) -> ClearDecision {
        if append { return .notRequested }
        guard let role else {
            return .skipped(reason: "no element was resolved, so there is no field to clear; the text goes in at the caret of whatever holds focus")
        }
        guard clearableRoles.contains(role) else {
            return .skipped(reason: "\(role.isEmpty ? "the element" : role) is not a text field, so its content was left alone")
        }
        guard focusConfirmed else {
            return .skipped(reason: "AX could not confirm focus on the field, and clearing without it would wipe whatever else holds focus")
        }
        return .clear
    }

    static func clearViaAX(_ e: AXElement) -> Bool {
        let current = e.stringValue
        if current?.isEmpty == true { return true }
        if let current {
            var range = CFRange(location: 0, length: current.utf16.count)
            if let axRange = AXValueCreate(.cfRange, &range),
               e.setAttribute(kAXSelectedTextRangeAttribute, value: axRange),
               selectedRange(e)?.length == range.length {
                return true
            }
        }
        guard e.setAttribute(kAXValueAttribute, value: "" as CFString) else { return false }
        return e.stringValue?.isEmpty == true
    }

    /// Position the caret at the end of a text field when `append: true`.
    static func moveCaretToEndViaAX(_ e: AXElement) {
        guard let current = e.stringValue else { return }
        var range = CFRange(location: current.utf16.count, length: 0)
        if let axRange = AXValueCreate(.cfRange, &range) {
            _ = e.setAttribute(kAXSelectedTextRangeAttribute, value: axRange)
        }
    }

    static func selectedRange(_ e: AXElement) -> CFRange? {
        guard let raw = e.readAttributes([kAXSelectedTextRangeAttribute])[kAXSelectedTextRangeAttribute],
              CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let value = raw as! AXValue
        guard AXValueGetType(value) == .cfRange else { return nil }
        var range = CFRange()
        return AXValueGetValue(value, .cfRange, &range) ? range : nil
    }

    // MARK: - Delivery

    enum Delivery<T: Sendable>: Sendable {
        case delivered(T)
        case refused(JSONValue)
    }

    static func deliver<T: Sendable>(
        pid: pid_t,
        foreground: Bool,
        _ body: @Sendable (_ target: pid_t?) -> T
    ) async throws -> Delivery<T> {
        switch try await deliverChunked(
            pid: pid,
            foreground: foreground,
            chunks: 1,
            progress: { _ in "" },
            onInterrupt: { _ in },
            body: { target, _ in body(target) }
        ) {
        case .delivered(let results): return .delivered(results[0])
        case .refused(let error): return .refused(error)
        }
    }

    static func deliverChunked<T: Sendable>(
        pid: pid_t,
        foreground: Bool,
        chunks: Int,
        progress: @Sendable (_ chunksSent: Int) -> String,
        onInterrupt: @Sendable (_ target: pid_t?) -> Void,
        body: @Sendable (_ target: pid_t?, _ chunk: Int) -> T
    ) async throws -> Delivery<[T]> {
        guard foreground else {
            return .delivered(await AXExecutor.app(pid).run { (0..<max(chunks, 0)).map { body(pid, $0) } })
        }
        switch try await ForegroundInput.performChunked(
            pid: pid, chunks: chunks, onInterrupt: { onInterrupt(nil) }, body: { body(nil, $0) }
        ) {
        case .posted(let results):
            return .delivered(results)
        case .interrupted(let requested, let frontmost, let posted):
            let message = posted.isEmpty
                ? ForegroundInput.refusalMessage(requested: requested, frontmost: frontmost)
                : ForegroundInput.interruptionMessage(requested: requested, frontmost: frontmost, progress: progress(posted.count))
            return .refused(ToolResult.error(message))
        }
    }

    static func coordinateInput(
        pid: pid_t,
        x: Double,
        y: Double,
        foreground: Bool,
        echoPoint: Bool = false,
        _ post: @Sendable (_ target: pid_t?, _ point: CGPoint) -> Void
    ) async throws -> JSONValue {
        let point = CGPoint(x: x, y: y)
        if case .refused(let error) = try await deliver(pid: pid, foreground: foreground, { post($0, point) }) {
            return error
        }
        return await coordinateResult(pid: pid, x: x, y: y, foreground: foreground, echoPoint: echoPoint)
    }

    static func dragInput(
        pid: pid_t,
        from start: CGPoint,
        to end: CGPoint,
        duration: Double,
        foreground: Bool
    ) async throws -> JSONValue {
        let plan = InputSimulator.DragPlan(from: start, to: end, duration: duration)
        let stepChunks = plan.stepChunks
        let last = stepChunks.count - 1
        let delivery = try await deliverChunked(
            pid: pid,
            foreground: foreground,
            chunks: stepChunks.count,
            progress: { "\($0) of \(stepChunks.count) drag segments" },
            onInterrupt: { InputSimulator.release(plan, pid: $0) },
            body: { target, chunk in
                if chunk == 0 { InputSimulator.press(plan, pid: target) }
                InputSimulator.move(plan, steps: stepChunks[chunk], pid: target)
                if chunk == last { InputSimulator.release(plan, pid: target) }
            }
        )
        if case .refused(let error) = delivery { return error }
        return await coordinateResult(pid: pid, x: start.x, y: start.y, foreground: foreground, echoPoint: false)
    }

    private static func coordinateResult(
        pid: pid_t,
        x: Double,
        y: Double,
        foreground: Bool,
        echoPoint: Bool
    ) async -> JSONValue {
        var extra: [String: JSONValue] = ["activated": .bool(foreground)]
        if echoPoint { extra["x"] = .double(x); extra["y"] = .double(y) }
        if !foreground, let warning = await offTargetWarning(pid: pid, x: x, y: y) {
            extra["warning"] = .string(warning)
        }
        return ToolResult.action(success: true, method: foreground ? "coordinate" : "coordinate-pid", extra: extra)
    }

    static let typeChunkCharacters = 24

    static func typingChunks(_ text: String) -> [String] {
        var chunks: [String] = []
        var index = text.startIndex
        while index < text.endIndex {
            let end = text.index(index, offsetBy: typeChunkCharacters, limitedBy: text.endIndex) ?? text.endIndex
            chunks.append(String(text[index..<end]))
            index = end
        }
        return chunks.isEmpty ? [""] : chunks
    }

    static func keystrokesMayBePosted(targetResolved: Bool, focusConfirmed: Bool) -> Bool {
        !targetResolved || focusConfirmed
    }

    static let focusUnconfirmedError = "Could not focus the matched element (AX refused or did not confirm kAXFocused), so NOTHING was typed: keystrokes posted to an unfocused control land in whatever else holds the app's focus. Click the element first, then call type_text again WITHOUT a selector to type at the caret, or pass foreground:true."

    // MARK: - Probe & Write Verification

    struct ElementProbe: Sendable {
        let role: String?
        let enabled: Bool
    }

    static func probe(_ element: AXElement) -> ElementProbe {
        let attrs = element.readAttributes([kAXRoleAttribute, kAXEnabledAttribute])
        return ElementProbe(role: attrs[kAXRoleAttribute] as? String, enabled: (attrs[kAXEnabledAttribute] as? Bool) ?? true)
    }

    static func disabledError(role: String, action: String) -> JSONValue {
        ToolResult.error("\(role) is disabled, so '\(action)' would have been a no-op. Satisfy whatever the control requires first, then retry.")
    }

    enum WriteVerification: Sendable {
        case landed
        case didNotLand(observed: String)
        case unverifiable
    }

    static let writeVerifyDeadline: Double = 0.6
    static let writeVerifyPollInterval: Double = 0.05

    static func verifyWrite(pid: pid_t, element: AXElement?, text: String, append: Bool) async throws -> WriteVerification {
        guard let element else { return .unverifiable }
        let deadline = Date().addingTimeInterval(writeVerifyDeadline)
        var observed: String?
        repeat {
            observed = await AXExecutor.app(pid).run { element.stringValue }
            if let observed {
                if append ? observed.contains(text) : observed == text { return .landed }
            }
            if Date() >= deadline { break }
            try await AXExecutor.pause(writeVerifyPollInterval)
        } while Date() < deadline
        guard let observed else { return .unverifiable }
        return .didNotLand(observed: observed)
    }

    static func oneLine(_ name: String) -> String {
        let flattened = name.split(whereSeparator: \.isNewline).joined(separator: " ")
        return flattened.count > 60 ? String(flattened.prefix(59)) + "..." : flattened
    }

    static func actionGloss(_ name: String) -> String {
        switch name {
        case "AXPress": return "activate it, the way a click would"
        case "AXConfirm": return "commit the current value, the way Return would"
        case "AXCancel": return "dismiss or revert, the way Escape would"
        case "AXShowMenu": return "open its context menu, the way a right-click would"
        case "AXIncrement": return "step the value up (sliders, steppers)"
        case "AXDecrement": return "step the value down (sliders, steppers)"
        case "AXPick": return "choose this item (menu and combo box entries)"
        case "AXRaise": return "bring this window to the front of its app"
        case "AXOpen": return "open what it represents (files, rows in a Finder list)"
        case "AXDelete": return "delete what it represents"
        case "AXScrollToVisible": return "scroll its container until it is on screen"
        case "AXZoomWindow": return "zoom the window"
        case "AXShowDefaultUI", "AXShowAlternateUI": return "swap between the default and alternate presentation"
        default: return "app-defined action"
        }
    }

    // MARK: - Tool Registration

    private static var pointerSchema: [String: JSONValue] {
        SelectorSchema.merged(into: ToolSchemas.merging(
            ToolSchemas.appAndPID,
            ToolSchemas.elementIdProperty,
            ToolSchemas.coordinates,
            ToolSchemas.foregroundProperty,
            [
                "scope": SelectorSchema.scopeProperty(default: "window"),
                "timeout": .object(["type": .string("number"), "description": .string("Seconds to retry finding the target element (default 4)"), "default": .int(4)]),
            ]
        ))
    }

    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "click",
            description: "Click a UI element by elementId, selector, or x/y coordinates without stealing focus. Works across AX, WebKit, CDP, Blender, and iOS Simulator.",
            inputSchema: ToolSchemas.object(pointerSchema),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let foreground = args?["foreground"]?.boolValue ?? false

                if let x = args?["x"]?.doubleValue, let y = args?["y"]?.doubleValue {
                    return try await coordinateInput(pid: pid, x: x, y: y, foreground: foreground, echoPoint: true) { target, point in
                        InputSimulator.click(at: point, pid: target)
                    }
                }

                let resolved: ResolvedElement
                switch try await resolveOrError(pid: pid, args: args) {
                case .resolved(let hit): resolved = hit
                case .error(let err): return err
                }

                enum PressOutcome: Sendable {
                    case pressed(role: String)
                    case disabled(role: String)
                    case refused(role: String)
                }
                let outcome: PressOutcome = await AXExecutor.app(pid).run {
                    let state = probe(resolved.element)
                    let role = state.role ?? resolved.searchRole ?? "element"
                    guard state.enabled else { return .disabled(role: role) }
                    return resolved.element.press() ? .pressed(role: role) : .refused(role: role)
                }
                switch outcome {
                case .disabled(let role):
                    return disabledError(role: role, action: "AXPress")
                case .refused(let role):
                    return ToolResult.error("Found \(role) but the press action was refused. Try clicking its coordinates (x/y from snapshot's frame) instead.")
                case .pressed(let role):
                    await noteActed(on: resolved.target, args: args)
                    return ToolResult.action(success: true, method: "accessibility", extra: [
                        "found": .bool(true),
                        "role": .string(role),
                        "staleHandle": .bool(resolved.staleHandle),
                    ])
                }
            }
        ))

        registry.register(.init(
            name: "double_click",
            description: "Double-click a UI element by elementId, selector, or x/y coordinates without stealing focus across AX, WebKit, and CDP.",
            inputSchema: ToolSchemas.object(pointerSchema),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let foreground = args?["foreground"]?.boolValue ?? false

                if let x = args?["x"]?.doubleValue, let y = args?["y"]?.doubleValue {
                    return try await coordinateInput(pid: pid, x: x, y: y, foreground: foreground) { target, point in
                        InputSimulator.doubleClick(at: point, pid: target)
                    }
                }

                let resolved: ResolvedElement
                switch try await resolveOrError(pid: pid, args: args) {
                case .resolved(let hit): resolved = hit
                case .error(let err): return err
                }

                enum DoublePressOutcome: Sendable {
                    case pressed(role: String)
                    case disabled(role: String)
                    case fallback(CGPoint, role: String)
                    case refusedNoGeometry(role: String)
                }
                let outcome: DoublePressOutcome = await AXExecutor.app(pid).run {
                    let state = probe(resolved.element)
                    let role = state.role ?? resolved.searchRole ?? "element"
                    guard state.enabled else { return .disabled(role: role) }
                    let first = resolved.element.press()
                    let second = resolved.element.press()
                    if first && second { return .pressed(role: role) }
                    guard let pos = resolved.element.position, let sz = resolved.element.size else {
                        return .refusedNoGeometry(role: role)
                    }
                    return .fallback(CGPoint(x: pos.x + sz.width / 2, y: pos.y + sz.height / 2), role: role)
                }

                switch outcome {
                case .disabled(let role):
                    return disabledError(role: role, action: "AXPress")
                case .refusedNoGeometry(let role):
                    return ToolResult.error("Found \(role) but the press action was refused and the element exposes no frame for a coordinate fallback.")
                case .fallback(let pt, let role):
                    if case .refused(let error) = try await deliver(pid: pid, foreground: foreground, { InputSimulator.doubleClick(at: pt, pid: $0) }) {
                        return error
                    }
                    await noteActed(on: resolved.target, args: args)
                    return ToolResult.action(success: true, method: foreground ? "coordinate-fallback" : "coordinate-fallback-pid", extra: [
                        "found": .bool(true), "role": .string(role), "activated": .bool(foreground),
                    ])
                case .pressed(let role):
                    await noteActed(on: resolved.target, args: args)
                    return ToolResult.action(success: true, method: "accessibility", extra: [
                        "found": .bool(true), "role": .string(role),
                    ])
                }
            }
        ))

        registry.register(.init(
            name: "right_click",
            description: "Right-click a UI element (AXShowMenu) or screen coordinates without stealing focus.",
            inputSchema: ToolSchemas.object(pointerSchema),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let foreground = args?["foreground"]?.boolValue ?? false
                if let x = args?["x"]?.doubleValue, let y = args?["y"]?.doubleValue {
                    return try await coordinateInput(pid: pid, x: x, y: y, foreground: foreground) { target, point in
                        InputSimulator.rightClick(at: point, pid: target)
                    }
                }

                let resolved: ResolvedElement
                switch try await resolveOrError(pid: pid, args: args) {
                case .resolved(let hit): resolved = hit
                case .error(let err): return err
                }

                enum ShowOutcome: Sendable {
                    case shown(role: String)
                    case disabled(role: String)
                    case refused(role: String)
                }
                let outcome: ShowOutcome = await AXExecutor.app(pid).run {
                    let state = probe(resolved.element)
                    let role = state.role ?? resolved.searchRole ?? "element"
                    guard state.enabled else { return .disabled(role: role) }
                    return resolved.element.showMenu() ? .shown(role: role) : .refused(role: role)
                }
                switch outcome {
                case .disabled(let role):
                    return disabledError(role: role, action: "AXShowMenu")
                case .refused(let role):
                    return ToolResult.error("Found \(role) but the showMenu action was refused")
                case .shown(let role):
                    await noteActed(on: resolved.target, args: args)
                    return ToolResult.action(success: true, method: "accessibility", extra: [
                        "found": .bool(true), "role": .string(role),
                    ])
                }
            }
        ))

        registry.register(.init(
            name: "type_text",
            description: "Type text into a field matched by elementId or selector (or the currently focused element), replacing existing content by default or appending when append:true. Works across AX, WebKit, CDP, and iOS Simulator.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.elementIdProperty,
                ToolSchemas.foregroundProperty,
                [
                    "text": .object(["type": .string("string"), "description": .string("Text to enter")]),
                    "append": .object(["type": .string("boolean"), "description": .string("Keep existing text and append instead of replacing (default false)"), "default": .bool(false)]),
                    "scope": SelectorSchema.scopeProperty(default: "window"),
                    "timeout": .object(["type": .string("number"), "description": .string("Seconds to retry finding the target element (default 4)"), "default": .int(4)]),
                ]
            )), required: ["text"]),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                guard let text = args?["text"]?.stringValue else {
                    throw ToolError.missingParameter("text")
                }
                let append = args?["append"]?.boolValue ?? false
                let foreground = args?["foreground"]?.boolValue ?? false
                let hasTarget = args?["elementId"] != nil
                    || AXElementSearchCriteria(from: args, maxResults: 1).hasAnyMatcher
                    || args?["index"] != nil
                    || args?["nth"] != nil

                var focusElement: AXElement?
                var focusRole: String?
                var actedTarget: ResolvedTarget?
                if hasTarget {
                    let resolved: ResolvedElement
                    switch try await resolveOrError(pid: pid, args: args) {
                    case .resolved(let hit): resolved = hit
                    case .error(let err): return err
                    }
                    // When append:true, NEVER overwrite the entire field via kAXValueAttribute.
                    if shouldAttemptAXValueReplace(append: append) {
                        switch try await setValueViaAX(pid: pid, element: resolved.element, text: text) {
                        case .set(let committed):
                            await noteActed(on: resolved.target, args: args)
                            var extra: [String: JSONValue] = [
                                "typed": .string(text), "found": .bool(true), "verified": .bool(true),
                            ]
                            if committed { extra["committed"] = .bool(true) }
                            return ToolResult.action(success: true, method: "accessibility", extra: extra)
                        case .fallback(let role):
                            (focusElement, focusRole) = (resolved.element, role)
                            actedTarget = resolved.target
                        }
                    } else {
                        let role = await AXExecutor.app(pid).run { resolved.element.role ?? "" }
                        (focusElement, focusRole) = (resolved.element, role)
                        actedTarget = resolved.target
                    }
                }

                let capturedFocus = focusElement
                let capturedRole = focusRole
                struct KeyboardDelivery: Sendable {
                    let focusSet: Bool?
                    let clear: ClearDecision
                    let cleared: Bool
                    let typed: Bool
                }

                let pieces = foreground ? typingChunks(text) : [text]
                let delivery = try await deliverChunked(
                    pid: pid,
                    foreground: foreground,
                    chunks: pieces.count,
                    progress: { sent in "\(pieces.prefix(sent).reduce(0) { $0 + $1.count }) of \(text.count) characters" },
                    onInterrupt: { _ in },
                    body: { target, chunk -> KeyboardDelivery? in
                        guard chunk == 0 else {
                            InputSimulator.typeText(pieces[chunk], pid: target)
                            return nil
                        }
                        var focusSet: Bool?
                        var focusConfirmed = false
                        if let element = capturedFocus {
                            let accepted = element.setAttribute(kAXFocusedAttribute, value: kCFBooleanTrue)
                            focusSet = accepted
                            focusConfirmed = accepted && (element.attribute(kAXFocusedAttribute) as Bool?) != false
                        }
                        guard keystrokesMayBePosted(targetResolved: capturedFocus != nil, focusConfirmed: focusConfirmed) else {
                            return KeyboardDelivery(focusSet: focusSet, clear: .notRequested, cleared: false, typed: false)
                        }
                        let decision = clearDecision(append: append, role: capturedFocus == nil ? nil : capturedRole, focusConfirmed: focusConfirmed)
                        var cleared = false
                        if case .clear = decision, let element = capturedFocus {
                            cleared = clearViaAX(element)
                        } else if append, let element = capturedFocus {
                            moveCaretToEndViaAX(element)
                        }
                        if !(append && pieces[0].isEmpty) {
                            InputSimulator.typeText(pieces[0], pid: target)
                        }
                        return KeyboardDelivery(focusSet: focusSet, clear: decision, cleared: cleared, typed: true)
                    }
                )

                let sent: KeyboardDelivery
                switch delivery {
                case .refused(let error): return error
                case .delivered(let results):
                    guard let first = results.first, let value = first else {
                        return ToolResult.error("type_text delivered nothing")
                    }
                    sent = value
                }
                guard sent.typed else { return ToolResult.error(focusUnconfirmedError) }

                // Appending an empty string is an explicit no-op (consistent with WebKit and CDP);
                // calling `observed.contains("")` in Swift returns false on non-empty strings.
                if append && text.isEmpty {
                    if let actedTarget { await noteActed(on: actedTarget, args: args) }
                    return ToolResult.action(success: true, method: "keyboard", extra: [
                        "typed": .string(""),
                        "appended": .bool(true),
                        "activated": .bool(foreground),
                        "verified": .bool(true),
                    ])
                }

                let verification = try await verifyWrite(pid: pid, element: capturedFocus, text: text, append: append || !sent.cleared)
                var extra: [String: JSONValue] = [
                    "typed": .string(text),
                    "appended": .bool(append),
                    "activated": .bool(foreground),
                ]
                if let focusSet = sent.focusSet { extra["focused"] = .bool(focusSet) }
                if !append {
                    extra["cleared"] = .bool(sent.cleared)
                    var clearNote: String?
                    switch sent.clear {
                    case .skipped(let reason): clearNote = reason
                    case .clear where !sent.cleared: clearNote = "AX refused to select or empty the field's existing text"
                    default: break
                    }
                    if let clearNote {
                        extra["clearSkipped"] = .string("Existing content was NOT cleared: \(clearNote).")
                    }
                }

                switch verification {
                case .landed:
                    if let actedTarget { await noteActed(on: actedTarget, args: args) }
                    extra["verified"] = .bool(true)
                    return ToolResult.action(success: true, method: "keyboard", extra: extra)
                case .didNotLand(let observed):
                    return ToolResult.error("Typed \(text.count) character(s) into the matched element but the text did NOT land; the field still reads '\(observed)'.")
                case .unverifiable:
                    extra["verified"] = .bool(false)
                    extra["verificationNote"] = .string(capturedFocus == nil
                        ? "No selector was given, so the text went to whatever held focus and there was no element to read back."
                        : "The element exposes no readable AXValue, so verify with read_text, assert_value, or screenshot_window.")
                    if let actedTarget { await noteActed(on: actedTarget, args: args) }
                    return ToolResult.action(success: true, method: "keyboard", extra: extra)
                }
            }
        ))

        registry.register(.init(
            name: "perform_action",
            description: "Discover or invoke any accessibility action exposed by a control (e.g. AXIncrement, AXConfirm, AXCancel). Omit action to list supported actions.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.elementIdProperty,
                [
                    "action": .object(["type": .string("string"), "description": .string("Accessibility action name; omit to list available actions")]),
                    "scope": SelectorSchema.scopeProperty(default: "window"),
                    "timeout": .object(["type": .string("number"), "description": .string("Seconds to retry finding the target element (default 4)"), "default": .int(4)]),
                ]
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                guard args?["elementId"] != nil
                    || AXElementSearchCriteria(from: args, maxResults: 1).hasAnyMatcher else {
                    return ToolResult.error("perform_action needs a target: pass elementId from a snapshot, or a selector (role/title/identifier/labelContains/...).")
                }

                let resolved: ResolvedElement
                switch try await resolveOrError(pid: pid, args: args) {
                case .resolved(let hit): resolved = hit
                case .error(let err): return err
                }

                struct Described: Sendable {
                    let role: String
                    let subrole: String?
                    let actions: [String]
                    let value: JSONValue?
                    let enabled: Bool
                }
                let described: Described = await AXExecutor.app(pid).run {
                    Described(
                        role: resolved.element.role ?? "unknown",
                        subrole: resolved.element.subrole,
                        actions: resolved.element.actionNames,
                        value: resolved.element.valueJSON,
                        enabled: resolved.element.isEnabled
                    )
                }

                guard let action = args?["action"]?.stringValue else {
                    var fields: [String: JSONValue] = [
                        "role": .string(described.role),
                        "enabled": .bool(described.enabled),
                        "actions": .array(described.actions.map { name in
                            .object(["name": .string(name), "does": .string(actionGloss(name))])
                        }),
                    ]
                    if let subrole = described.subrole { fields["subrole"] = .string(subrole) }
                    if let value = described.value { fields["value"] = value }
                    if described.actions.isEmpty {
                        fields["note"] = .string("This element exposes no accessibility actions. Interact with its parent or click its frame coordinates.")
                    }
                    return ToolResult.json(.object(fields))
                }

                guard described.actions.contains(action) else {
                    let available = described.actions.isEmpty
                        ? "it exposes none at all"
                        : "it exposes: \(described.actions.map(oneLine).joined(separator: ", "))"
                    return ToolResult.error("\(described.role) does not support '\(action)' (\(available)). Call perform_action without `action` for the full list.")
                }
                guard described.enabled else {
                    return disabledError(role: described.role, action: action)
                }

                let performed = await AXExecutor.app(pid).run { resolved.element.performAction(action) }
                guard performed else {
                    return ToolResult.error("\(described.role) advertises '\(action)' but refused it. Re-snapshot and retry.")
                }
                await noteActed(on: resolved.target, args: args)
                let after = await AXExecutor.app(pid).run { resolved.element.valueJSON }
                var extra: [String: JSONValue] = [
                    "action": .string(action),
                    "role": .string(described.role),
                ]
                if let after { extra["value"] = after }
                return ToolResult.action(success: true, method: "accessibility", extra: extra)
            }
        ))

        registry.register(.init(
            name: "send_shortcut",
            description: "Send a keyboard shortcut (e.g. Cmd+S, Return, Escape) to a target app or WebKit page without stealing focus.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.foregroundProperty,
                [
                    "key": .object(["type": .string("string"), "description": .string("Key name (e.g. 's', 'return', 'tab', 'escape', 'f5')")]),
                    "modifiers": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Modifiers: 'cmd', 'shift', 'opt'/'alt', 'ctrl'"),
                    ]),
                ]
            ), required: ["key"]),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                guard let keyName = args?["key"]?.stringValue else {
                    throw ToolError.missingParameter("key")
                }
                guard let keyCode = InputSimulator.keyCode(for: keyName) else {
                    throw ToolError.invalidParameter("Unknown key: \(keyName)")
                }
                let modNames = args?["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let flags = InputSimulator.modifierFlags(from: modNames)
                let foreground = args?["foreground"]?.boolValue ?? false

                if case .refused(let error) = try await deliver(pid: pid, foreground: foreground, {
                    InputSimulator.sendShortcut(keyCode: keyCode, modifiers: flags, pid: $0)
                }) {
                    return error
                }
                return ToolResult.action(success: true, method: "keyboard", extra: [
                    "activated": .bool(foreground),
                    "key": .string(keyName),
                ])
            }
        ))
    }
}
