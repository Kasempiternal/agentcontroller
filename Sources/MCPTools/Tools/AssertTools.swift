import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer

/// Assertion tools for QA checkpoints across AX, WebKit, and CDP.
struct AssertTools {
    private static let defaultTimeout = 7.0
    private static let defaultPollInterval = 0.4
    /// Gap between two confirming empty walks for `assert_not_visible`.
    private static let confirmationGap = 0.15

    static func register(in registry: ToolRegistry) {
        registerAssertVisible(in: registry)
        registerAssertNotVisible(in: registry)
        registerAssertValue(in: registry)
    }

    // MARK: - assert_visible

    private static func registerAssertVisible(in registry: ToolRegistry) {
        registry.register(.init(
            name: "assert_visible",
            description: "Assert that an element matching the selector appears within timeout seconds; returns {passed:true} or isError.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "timeout": .object(["type": .string("number"), "description": .string("Seconds to poll before failing (default 7)"), "default": .int(7)]),
                    "pollInterval": .object(["type": .string("number"), "description": .string("Poll interval in seconds (default 0.4)"), "default": .double(0.4)]),
                    "scope": SelectorSchema.scopeProperty(default: "app"),
                ]
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                try SearchScope.validate(args)
                let timeout = args?["timeout"]?.doubleValue ?? defaultTimeout
                let pollInterval = args?["pollInterval"]?.doubleValue ?? defaultPollInterval
                let criteria = AXElementSearchCriteria(from: args, maxResults: 1)
                if let problem = selectorProblem(tool: "assert_visible", args: args, criteria: criteria) {
                    return ToolResult.error(problem)
                }

                struct Hit: Sendable {
                    let role: String
                    let path: String
                }

                let result = try await Polling.until(timeout: timeout, interval: pollInterval) {
                    let found = await AXExecutor.app(pid).run { () -> Hit? in
                        let root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                        guard let r = AXElementSearch.find(root: root, criteria: criteria).first else { return nil }
                        return Hit(role: r.element.role ?? "unknown", path: r.path)
                    }
                    return (found, found != nil)
                }

                guard let hit = result.value else {
                    return ToolResult.error("assert_visible FAILED: no element matched \(selectorDescription(args)) within \(timeout)s")
                }
                return ToolResult.json(.object([
                    "passed": .bool(true),
                    "elapsed": .double(result.elapsed),
                    "role": .string(hit.role),
                    "path": .string(hit.path),
                    "backend": .string("ax"),
                ]))
            }
        ))
    }

    // MARK: - assert_not_visible

    private static func registerAssertNotVisible(in registry: ToolRegistry) {
        registry.register(.init(
            name: "assert_not_visible",
            description: "Assert that no element matches the selector (two consecutive conclusive empty reads on AX; non-mutating check on WebKit/CDP).",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "timeout": .object(["type": .string("number"), "description": .string("Seconds to poll waiting for absence (default 7)"), "default": .int(7)]),
                    "pollInterval": .object(["type": .string("number"), "description": .string("Poll interval in seconds (default 0.4)"), "default": .double(0.4)]),
                    "scope": SelectorSchema.scopeProperty(default: "app"),
                ]
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                try SearchScope.validate(args)
                let timeout = min(max(args?["timeout"]?.doubleValue ?? defaultTimeout, 0), 300)
                let pollInterval = max(args?["pollInterval"]?.doubleValue ?? defaultPollInterval, 0.05)
                let criteria = AXElementSearchCriteria(from: args, maxResults: 1)
                if let problem = selectorProblem(tool: "assert_not_visible", args: args, criteria: criteria) {
                    return ToolResult.error(problem)
                }

                let start = Date()
                var judge = NotVisibleJudge()
                while true {
                    try Task.checkCancellation()
                    let walk = await AXExecutor.app(pid).run { () -> (found: Bool, probe: AXSearchProbe, alive: Bool) in
                        guard AXElement.isProcessAlive(pid) else { return (false, .empty, false) }
                        let root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                        let (results, probe) = AXElementSearch.findProbing(root: root, criteria: criteria)
                        return (!results.isEmpty, probe, true)
                    }
                    let observation = NotVisibleJudge.observe(found: walk.found, probe: walk.probe, processAlive: walk.alive)
                    if judge.record(observation) {
                        return ToolResult.json(.object([
                            "passed": .bool(true),
                            "elapsed": .double(Date().timeIntervalSince(start)),
                            "nodesVisited": .int(walk.probe.nodesVisited),
                            "backend": .string("ax"),
                        ]))
                    }
                    if judge.consecutiveAbsent == 0 && Date().timeIntervalSince(start) >= timeout { break }
                    let gap = judge.consecutiveAbsent > 0 ? confirmationGap : pollInterval
                    try await AXExecutor.pause(gap)
                }

                if case .inconclusive(let reason)? = judge.last {
                    return ToolResult.error("assert_not_visible could NOT verify \(selectorDescription(args)): \(reason). This is not a pass; the element may still be there.")
                }
                return ToolResult.error("assert_not_visible FAILED: element matching \(selectorDescription(args)) was still present after \(timeout)s")
            }
        ))
    }

    // MARK: - assert_value

    private static func registerAssertValue(in registry: ToolRegistry) {
        registry.register(.init(
            name: "assert_value",
            description: "Assert an element's value or state (equals, contains, enabled, focused, checked) within timeout seconds; returns {passed:true} or isError with expected vs actual.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.elementIdProperty,
                [
                    "equals": .object(["type": .string("string"), "description": .string("Exact expected value or text")]),
                    "contains": .object(["type": .string("string"), "description": .string("Case-insensitive substring expected in value or text")]),
                    "enabled": .object(["type": .string("boolean"), "description": .string("Expected enabled state")]),
                    "focused": .object(["type": .string("boolean"), "description": .string("Expected focused state")]),
                    "checked": .object(["type": .string("boolean"), "description": .string("Expected checked/toggled state")]),
                    "timeout": .object(["type": .string("number"), "description": .string("Seconds to poll before failing (default 7)"), "default": .int(7)]),
                    "pollInterval": .object(["type": .string("number"), "description": .string("Poll interval in seconds (default 0.4)"), "default": .double(0.4)]),
                    "scope": SelectorSchema.scopeProperty(default: "app"),
                ]
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                try SearchScope.validate(args)
                let timeout = args?["timeout"]?.doubleValue ?? defaultTimeout
                let pollInterval = args?["pollInterval"]?.doubleValue ?? defaultPollInterval
                let handleId = args?["elementId"]?.stringValue
                let criteria = AXElementSearchCriteria(from: args, maxResults: 1)

                if handleId == nil, let problem = selectorProblem(tool: "assert_value", args: args, criteria: criteria) {
                    return ToolResult.error(problem)
                }

                let expectEquals = args?["equals"]?.stringValue
                let expectContains = args?["contains"]?.stringValue
                let expectEnabled = args?["enabled"]?.boolValue
                let expectFocused = args?["focused"]?.boolValue
                let expectChecked = args?["checked"]?.boolValue

                var resolvedHandle: AXElement?
                if let handleId {
                    switch await HandleRegistry.shared.lookupAX(handleId, expectedPID: pid) {
                    case .live(let el):
                        resolvedHandle = el
                    case .busy:
                        return InteractionTools.busyHandleError(handleId)
                    case .stale:
                        if !criteria.hasAnyMatcher {
                            return InteractionTools.staleHandleError(handleId)
                        }
                    }
                }
                let handleElement = resolvedHandle

                let poll = try await Polling.until(timeout: timeout, interval: pollInterval) {
                    let snap = await AXExecutor.app(pid).run { () -> AssertValueSnapshot in
                        let targetElement: AXElement?
                        if let handleElement, handleElement.role != nil {
                            targetElement = handleElement
                        } else if criteria.hasAnyMatcher {
                            let root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                            targetElement = AXElementSearch.find(root: root, criteria: criteria).first?.element
                        } else {
                            targetElement = nil
                        }
                        guard let el = targetElement else {
                            return AssertValueSnapshot(found: false, valueString: nil, title: nil, label: nil,
                                                       isEnabled: false, isFocused: false, checked: nil)
                        }
                        return AssertValueSnapshot(
                            found: true,
                            valueString: stringFor(el.valueJSON) ?? el.stringValue,
                            title: el.title,
                            label: el.label,
                            isEnabled: el.isEnabled,
                            isFocused: el.isFocused,
                            checked: boolFromValue(el.valueJSON)
                        )
                    }
                    let satisfied = snap.found && evaluate(
                        snap: snap,
                        equals: expectEquals, contains: expectContains,
                        enabled: expectEnabled, focused: expectFocused, checked: expectChecked
                    ) == nil
                    return (snap, satisfied)
                }

                if poll.satisfied {
                    var fields: [String: JSONValue] = [
                        "passed": .bool(true),
                        "elapsed": .double(poll.elapsed),
                        "value": poll.value.valueString.map { JSONValue.string($0) } ?? .null,
                        "enabled": .bool(poll.value.isEnabled),
                        "focused": .bool(poll.value.isFocused),
                        "backend": .string("ax"),
                    ]
                    if let checked = poll.value.checked { fields["checked"] = .bool(checked) }
                    return ToolResult.json(.object(fields))
                }

                if !poll.value.found {
                    return ToolResult.error("assert_value FAILED: no element matched \(selectorDescription(args)) within \(timeout)s")
                }
                let reason = evaluate(
                    snap: poll.value,
                    equals: expectEquals, contains: expectContains,
                    enabled: expectEnabled, focused: expectFocused, checked: expectChecked
                ) ?? "condition not met"
                return ToolResult.error("assert_value FAILED for \(selectorDescription(args)): \(reason)")
            }
        ))
    }

    // MARK: - Evaluation

    static func evaluate(
        snap: AssertValueSnapshot,
        equals: String?, contains: String?,
        enabled: Bool?, focused: Bool?, checked: Bool?
    ) -> String? {
        let actualText = snap.valueString ?? snap.title ?? snap.label ?? ""
        if let eq = equals, actualText != eq {
            return "expected value == \"\(eq)\" but got \"\(actualText)\""
        }
        if let sub = contains, !actualText.localizedCaseInsensitiveContains(sub) {
            return "expected value to contain \"\(sub)\" but got \"\(actualText)\""
        }
        if let en = enabled, snap.isEnabled != en {
            return "expected enabled == \(en) but got \(snap.isEnabled)"
        }
        if let fo = focused, snap.isFocused != fo {
            return "expected focused == \(fo) but got \(snap.isFocused)"
        }
        if let ck = checked {
            guard let actual = snap.checked else {
                return "expected checked == \(ck) but the element exposes no checked state (its AXValue is not a boolean/number)"
            }
            if actual != ck {
                return "expected checked == \(ck) but got \(actual)"
            }
        }
        return nil
    }

    // MARK: - Value helpers

    static func stringFor(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case .string(let s): return s
        case .bool(let b): return b ? "1" : "0"
        case .int(let i): return String(i)
        case .double(let d): return String(d)
        default: return nil
        }
    }

    static func boolFromValue(_ value: JSONValue?) -> Bool? {
        guard let value else { return nil }
        switch value {
        case .bool(let b): return b
        case .int(let i): return i != 0
        case .double(let d): return d != 0
        case .string(let s):
            let l = s.lowercased()
            if l == "1" || l == "true" { return true }
            if l == "0" || l == "false" { return false }
            return nil
        default: return nil
        }
    }

    private static let matcherKeys = ["role", "title", "titleContains", "identifier", "value",
                                      "description", "descriptionContains", "labelContains"]

    private static let recognizedKeys: Set<String> = Set(matcherKeys).union([
        "app", "pid", "elementId", "timeout", "pollInterval", "scope", "index", "nth", "includeMenus",
        "equals", "contains", "enabled", "focused", "checked",
        "url", "browser", "headless", "profile", "page", "width", "height",
        "colorScheme", "deviceScaleFactor", "allowFile", "settleMs", "reload",
    ])

    static func selectorProblem(tool: String, args: JSONValue?, criteria: AXElementSearchCriteria) -> String? {
        guard !criteria.hasAnyMatcher else { return nil }
        var details: [String] = []
        if case .object(let dict)? = args {
            let unknown = dict.keys.filter { !recognizedKeys.contains($0) }.sorted()
            if !unknown.isEmpty { details.append("unrecognized argument(s): \(unknown.joined(separator: ", "))") }
            let wrongType = matcherKeys.filter { dict[$0] != nil && dict[$0]?.stringValue == nil }
            if !wrongType.isEmpty { details.append("matcher(s) ignored because they are not strings: \(wrongType.joined(separator: ", "))") }
        }
        let suffix = details.isEmpty ? "" : " (\(details.joined(separator: "; ")))"
        return "\(tool): no usable selector\(suffix). An empty selector matches nothing, so the result would say nothing about the UI. Pass at least one of: \(matcherKeys.joined(separator: ", "))."
    }

    static func selectorDescription(_ args: JSONValue?) -> String {
        var parts: [String] = []
        if let id = args?["elementId"]?.stringValue { parts.append("elementId=\"\(id)\"") }
        for key in matcherKeys + ["index"] {
            if let v = args?[key] {
                if let s = v.stringValue { parts.append("\(key)=\"\(s)\"") }
                else if let i = v.intValue { parts.append("\(key)=\(i)") }
            }
        }
        return parts.isEmpty ? "<no selector>" : parts.joined(separator: ", ")
    }
}

struct AssertValueSnapshot: Sendable {
    let found: Bool
    let valueString: String?
    let title: String?
    let label: String?
    let isEnabled: Bool
    let isFocused: Bool
    let checked: Bool?
}

struct NotVisibleJudge {
    static let confirmationsRequired = 2

    enum Observation: Equatable {
        case present
        case absent
        case inconclusive(String)
    }

    private(set) var consecutiveAbsent = 0
    private(set) var last: Observation?

    static func observe(found: Bool, probe: AXSearchProbe, processAlive: Bool) -> Observation {
        guard processAlive else { return .inconclusive("the target process has exited") }
        if found { return .present }
        if probe.isConclusive { return .absent }
        if probe.rootUnreadable {
            return .inconclusive("the app did not answer accessibility reads (hung, busy, or Accessibility permission missing)")
        }
        if probe.nodesVisited <= 1 {
            return .inconclusive("the search saw only \(probe.nodesVisited) element(s); the app exposes no accessibility tree there")
        }
        return .inconclusive("\(probe.unreadableNodes) of \(probe.nodesVisited) elements could not be read, so parts of the tree were never searched")
    }

    mutating func record(_ observation: Observation) -> Bool {
        last = observation
        if observation == .absent { consecutiveAbsent += 1 } else { consecutiveAbsent = 0 }
        return consecutiveAbsent >= Self.confirmationsRequired
    }
}
