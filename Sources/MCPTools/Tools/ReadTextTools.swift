import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer

/// Cheap text extraction for content verification across AX, WebKit, and CDP.
struct ReadTextTools {
    static func register(in registry: ToolRegistry) {
        registerReadText(in: registry)
        registerReadAllText(in: registry)
    }

    // MARK: - read_text

    private static func registerReadText(in registry: ToolRegistry) {
        registry.register(.init(
            name: "read_text",
            description: "Read the text or value of a single element matched by elementId or selector across AX, WebKit, and CDP.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.elementIdProperty,
                ["scope": SelectorSchema.scopeProperty(default: "app")]
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                try SearchScope.validate(args)
                let handleId = args?["elementId"]?.stringValue
                let criteria = AXElementSearchCriteria(from: args, maxResults: 1)

                var cached: AXElement?
                if let handleId {
                    switch await HandleRegistry.shared.lookupAX(handleId, expectedPID: pid) {
                    case .live(let el): cached = el
                    case .busy: return InteractionTools.busyHandleError(handleId)
                    case .stale:
                        if !criteria.hasAnyMatcher {
                            return InteractionTools.staleHandleError(handleId)
                        }
                    }
                }
                let resolvedCached = cached

                let text: String? = await AXExecutor.app(pid).run {
                    if let el = resolvedCached, el.role != nil {
                        return el.stringValue ?? el.title ?? el.label ?? ""
                    }
                    let root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                    guard let r = AXElementSearch.find(root: root, criteria: criteria).first else { return nil }
                    let el = r.element
                    return el.stringValue ?? el.title ?? el.label ?? ""
                }

                guard let text else {
                    return ToolResult.error("read_text: no element matched \(AssertTools.selectorDescription(args))")
                }
                return ToolResult.json(.object([
                    "text": .string(text),
                    "backend": .string("ax"),
                ]))
            }
        ))
    }

    // MARK: - read_all_text

    private static func registerReadAllText(in registry: ToolRegistry) {
        registry.register(.init(
            name: "read_all_text",
            description: "Read all visible text from an app window or web page, returning a unified {text, items, count, backend} payload.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "role": .object(["type": .string("string"), "description": .string("AX role filter for native apps (default 'AXStaticText')"), "default": .string("AXStaticText")]),
                    "maxResults": .object(["type": .string("integer"), "description": .string("Maximum items to collect (default 200)"), "default": .int(200)]),
                    "scope": SelectorSchema.scopeProperty(default: "app"),
                    "windowIndex": .object(["type": .string("integer"), "description": .string("Optional 0-based window index for native targets")]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                try SearchScope.validate(args)
                let role = args?["role"]?.stringValue ?? "AXStaticText"
                let maxResults = args?["maxResults"]?.intValue ?? 200
                let windowIndex = args?["windowIndex"]?.intValue
                let criteria = AXElementSearchCriteria(role: role, maxResults: maxResults)

                let texts: [String] = await AXExecutor.app(pid).run {
                    let root: AXElement
                    if let windowIndex {
                        let app = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
                        let windows = app.windows
                        root = windows.indices.contains(windowIndex) ? windows[windowIndex] : app
                    } else {
                        root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                    }
                    let results = AXElementSearch.find(root: root, criteria: criteria)
                    return results.compactMap { r -> String? in
                        let el = r.element
                        let t = el.stringValue ?? el.title ?? el.label
                        guard let t, !t.isEmpty else { return nil }
                        return t
                    }
                }

                return WebJS.formatReadAllText(items: texts, backend: "ax")
            }
        ))
    }
}
