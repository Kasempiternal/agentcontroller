import Foundation
import CoreJSON
import MCPServer

/// Shared web selector matching, value assertions, async JS evaluation retry, and query
/// response builders used by both `WebKitRouter` and `WebCDPBackend`/`BackendRouter`.
struct WebSelector: Equatable, Sendable {
    var role: String?
    var identifier: String?
    var exactText: [String] = []
    var containsText: [String] = []
    var index: Int?

    /// Selector keys accepted by AX tools that web DOM/AX selectors cannot match directly.
    static let unsupportedKeys = ["value"]

    var isEmpty: Bool {
        role == nil && identifier == nil && exactText.isEmpty && containsText.isEmpty
    }

    var summary: String {
        var parts: [String] = []
        if let role { parts.append("role=\(role)") }
        if let identifier { parts.append("identifier=\(identifier)") }
        parts += exactText.map { "text=\($0)" }
        parts += containsText.map { "text~\($0)" }
        return parts.isEmpty ? "(any element)" : parts.joined(separator: ", ")
    }

    static func parse(_ arguments: JSONValue?) throws -> WebSelector {
        for key in unsupportedKeys where arguments?[key] != nil {
            throw ToolError.invalidParameter("\(key) is not supported on web pages; use labelContains, role, or identifier")
        }
        func text(_ key: String) -> String? {
            guard let value = arguments?[key]?.stringValue, !value.isEmpty else { return nil }
            return value
        }
        var selector = WebSelector()
        selector.role = text("role")
        selector.identifier = text("identifier")
        selector.exactText = ["title", "description"].compactMap(text)
        selector.containsText = ["titleContains", "descriptionContains", "labelContains"].compactMap(text)
        selector.index = arguments?["index"]?.intValue
        return selector
    }

    /// Chrome/WebKit report "textbox"/"radio"; AX callers pass AXTextField/AXRadioButton.
    static func normalizedRole(_ role: String) -> String {
        var value = role.lowercased()
        if value.hasPrefix("ax") { value = String(value.dropFirst(2)) }
        let aliases = [
            "textfield": "textbox",
            "searchfield": "searchbox",
            "radiobutton": "radio",
            "statictext": "text",
            "textarea": "textbox",
        ]
        return aliases[value] ?? value
    }

    /// Match role/label/identifier criteria across generic web entries.
    func matches(role refRole: String, label: String, hasIdentifier: Bool) -> Bool {
        if let role, Self.normalizedRole(role) != Self.normalizedRole(refRole) { return false }
        if identifier != nil, !hasIdentifier { return false }
        if exactText.contains(where: { $0.caseInsensitiveCompare(label) != .orderedSame }) { return false }
        if containsText.contains(where: { !label.localizedCaseInsensitiveContains($0) }) { return false }
        return true
    }

    /// Indices of the CDP refs that satisfy every criterion, in snapshot order.
    func select(_ refs: [RoutedRef], identifiedNodes: Set<Int>?) -> [Int] {
        var hits: [Int] = []
        for (position, ref) in refs.enumerated() {
            guard case .cdp(_, _, let node, let refRole, let label) = ref else { continue }
            let hasIdent = identifiedNodes?.contains(node) ?? false
            if matches(role: refRole, label: label, hasIdentifier: hasIdent) {
                hits.append(position)
            }
        }
        guard let index else { return hits }
        return hits.indices.contains(index) ? [hits[index]] : []
    }

    static func cssSelector(forIdentifier identifier: String) -> String {
        let quoted = identifier
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
            .replacingOccurrences(of: "\n", with: "\\a ")
        return ["id", "data-testid", "data-test-id", "data-test", "name"]
            .map { "[\($0)=\"\(quoted)\"]" }
            .joined(separator: ",")
    }
}

typealias CDPSelector = WebSelector

/// Shared `assert_value` expectation evaluator for AX, WebKit, and CDP.
struct ValueAssertion: Equatable, Sendable {
    var equals: String?
    var contains: String?
    var enabled: Bool?
    var focused: Bool?
    var checked: Bool?

    var hasAnyExpectation: Bool {
        equals != nil || contains != nil || enabled != nil || focused != nil || checked != nil
    }

    static func parse(_ arguments: JSONValue?) throws -> ValueAssertion {
        let assertion = ValueAssertion(
            equals: arguments?["equals"]?.stringValue,
            contains: arguments?["contains"]?.stringValue,
            enabled: arguments?["enabled"]?.boolValue,
            focused: arguments?["focused"]?.boolValue,
            checked: arguments?["checked"]?.boolValue
        )
        guard assertion.hasAnyExpectation else {
            throw ToolError.missingParameter("At least one expectation: equals, contains, enabled, focused, or checked")
        }
        return assertion
    }

    struct Observed: Equatable, Sendable {
        var value: String
        var enabled: Bool
        var focused: Bool
        var checked: Bool?
    }

    func mismatches(for observed: Observed) -> [String] {
        var failures: [String] = []
        if let expected = equals, observed.value != expected {
            failures.append("equals: expected '\(expected)', got '\(observed.value)'")
        }
        if let expected = contains, !observed.value.localizedCaseInsensitiveContains(expected) {
            failures.append("contains: expected '\(expected)' in '\(observed.value)'")
        }
        if let expected = enabled, observed.enabled != expected {
            failures.append("enabled: expected \(expected), got \(observed.enabled)")
        }
        if let expected = focused, observed.focused != expected {
            failures.append("focused: expected \(expected), got \(observed.focused)")
        }
        if let expected = checked {
            let actual = observed.checked ?? false
            if actual != expected {
                failures.append("checked: expected \(expected), got \(actual)")
            }
        }
        return failures
    }
}

/// Shared execution and formatting helpers for WebKit and CDP page drivers.
enum WebPageDriver {
    /// Execute agent-supplied JS with expression-vs-statement auto-fallback, full exception
    /// extraction, and unified `maxOutputBytes`/`outputPath` result formatting.
    static func evaluateCode(
        code: String,
        arguments: JSONValue,
        backend: String,
        run: (_ asStatements: Bool) async throws -> JSONValue
    ) async throws -> JSONValue {
        let initialStatements = WebJS.looksLikeStatements(code)
        let envelope: JSONValue
        do {
            envelope = try await run(initialStatements)
        } catch {
            if !initialStatements, isLikelySyntaxError(error) {
                envelope = try await run(true)
            } else {
                throw error
            }
        }
        let value = try WebJS.unwrapEnvelope(envelope)
        return try WebJS.formatCodeResult(backend: backend, value: value, arguments: arguments)
    }

    /// Detect parse-time JS syntax errors so a multi-statement snippet missed by the heuristic
    /// automatically retries wrapped as a statement block.
    static func isLikelySyntaxError(_ error: Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return text.contains("syntaxerror")
            || text.contains("unexpected token")
            || text.contains("unexpected identifier")
            || text.contains("unexpected keyword")
            || text.contains("expected ')'")
    }

    /// Format a `list_tabs` payload with the canonical v4 shape.
    static func formatTabList(
        backend: String,
        browser: String?,
        tabs: [JSONValue]
    ) -> JSONValue {
        var fields: [String: JSONValue] = [
            "backend": .string(backend),
            "count": .int(tabs.count),
            "tabs": .array(tabs),
        ]
        if let browser { fields["browser"] = .string(browser) }
        return ToolResult.json(.object(fields))
    }

    /// Format a `close_tab` payload with the canonical v4 shape.
    static func formatCloseTab(
        closed: Int,
        backend: String,
        browser: String?,
        url: String?
    ) -> JSONValue {
        var fields: [String: JSONValue] = [
            "closed": .bool(closed > 0),
            "count": .int(closed),
            "backend": .string(backend),
        ]
        if let browser { fields["browser"] = .string(browser) }
        if let url, !url.isEmpty { fields["url"] = .string(url) }
        return ToolResult.json(.object(fields))
    }

    /// Build a consistent stale/unknown handle error message across AX, WebKit, and CDP.
    static func staleHandleMessage(_ id: String) -> String {
        "Stale or unknown elementId '\(id)': that element is gone or from a previous snapshot/page. Call snapshot again for fresh IDs."
    }
}
