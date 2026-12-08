import Foundation
import ApplicationServices
import AccessibilityEngine
import CoreJSON
import MCPServer

struct InspectionTools {
    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "get_element_tree",
            description: "Return the hierarchical accessibility UI element tree for a running application.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "maxDepth": .object(["type": .string("integer"), "description": .string("Maximum traversal depth (default 5)"), "default": .int(5)]),
                    "maxElements": .object(["type": .string("integer"), "description": .string("Maximum nodes returned (default 2000)"), "default": .int(2000)]),
                    "windowIndex": .object(["type": .string("integer"), "description": .string("Optional 0-based window index")]),
                    "detail": .object([
                        "type": .string("string"),
                        "enum": .array([.string("lean"), .string("full")]),
                        "default": .string("lean"),
                        "description": .string("'lean' (default) or 'full' attribute set"),
                    ]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let maxDepth = args?["maxDepth"]?.intValue ?? 5
                let maxElements = max(1, args?["maxElements"]?.intValue ?? 2000)
                let windowIndex = args?["windowIndex"]?.intValue
                let detail: AXTreeDetail
                if let rawDetail = args?["detail"]?.stringValue {
                    guard let parsed = AXTreeDetail(rawValue: rawDetail.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) else {
                        throw ToolError.invalidParameter("detail must be 'lean' or 'full', got '\(rawDetail)'")
                    }
                    detail = parsed
                } else {
                    detail = .lean
                }
                let tree = await AXExecutor.app(pid).run {
                    let appElement = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
                    let root: AXElement
                    if let windowIndex {
                        let windows = appElement.windows
                        root = windows.indices.contains(windowIndex) ? windows[windowIndex] : appElement
                    } else {
                        root = appElement
                    }
                    return AXElementTree.buildTree(root: root, maxDepth: maxDepth, detail: detail, nodeBudget: maxElements)
                }
                return ToolResult.json(tree)
            }
        ))

        registry.register(.init(
            name: "find_elements",
            description: "Search for UI elements by role, title, identifier, description, value, or labelContains across AX, WebKit, and CDP.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "maxResults": .object(["type": .string("integer"), "description": .string("Maximum matching elements to return (default 20)"), "default": .int(20)]),
                    "scope": SelectorSchema.scopeProperty(default: "app"),
                ]
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                try SearchScope.validate(args)
                let criteria = AXElementSearchCriteria(from: args, maxResults: args?["maxResults"]?.intValue ?? 20)

                let items: [JSONValue] = await AXExecutor.app(pid).run {
                    let root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                    return AXElementSearch.find(root: root, criteria: criteria).map { r in
                        let a = r.element.readAttributes([
                            kAXRoleAttribute, kAXTitleAttribute, kAXIdentifierAttribute, kAXValueAttribute,
                            kAXDescriptionAttribute, kAXPositionAttribute, kAXSizeAttribute, kAXEnabledAttribute,
                        ])
                        var fields: [String: JSONValue] = [
                            "path": .string(r.path),
                            "depth": .int(r.depth),
                            "role": .string((a[kAXRoleAttribute] as? String) ?? "unknown"),
                        ]
                        if let t = a[kAXTitleAttribute] as? String, !t.isEmpty { fields["title"] = .string(t) }
                        if let id = a[kAXIdentifierAttribute] as? String, !id.isEmpty { fields["identifier"] = .string(id) }
                        if let v = a[kAXValueAttribute] as? String, !v.isEmpty { fields["value"] = .string(v) }
                        if let d = a[kAXDescriptionAttribute] as? String, !d.isEmpty { fields["description"] = .string(d) }
                        if let pos = AXValueExtract.point(a[kAXPositionAttribute]) {
                            fields["position"] = .object(["x": .double(pos.x), "y": .double(pos.y)])
                        }
                        if let sz = AXValueExtract.size(a[kAXSizeAttribute]) {
                            fields["size"] = .object(["width": .double(sz.width), "height": .double(sz.height)])
                        }
                        fields["enabled"] = .bool((a[kAXEnabledAttribute] as? Bool) ?? true)
                        fields["actions"] = .array(r.element.actionNames.map { .string($0) })
                        return .object(fields)
                    }
                }

                return ToolResult.json(.object([
                    "backend": .string("ax"),
                    "count": .int(items.count),
                    "elements": .array(items),
                ]))
            }
        ))

        registry.register(.init(
            name: "get_element_attributes",
            description: "Inspect all accessibility attributes and supported actions of a UI element matched by elementId or selector.",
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

                enum Lookup: Sendable {
                    case notFound
                    case unreadable
                    case attributes(JSONValue)
                }
                let result = await AXExecutor.app(pid).run { () -> Lookup in
                    let element: AXElement
                    let path: String
                    if let el = resolvedCached, el.role != nil {
                        element = el
                        path = handleId ?? "handle"
                    } else {
                        let root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                        guard let first = AXElementSearch.find(root: root, criteria: criteria).first else { return .notFound }
                        element = first.element
                        path = first.path
                    }

                    let names = element.attributeNames
                    let raw = element.readAttributes(names)
                    if raw.isEmpty && !names.isEmpty { return .unreadable }
                    var attrs: [String: JSONValue] = [:]
                    for name in names {
                        guard let value = raw[name] else {
                            attrs[name] = .string("[empty]")
                            continue
                        }
                        attrs[name] = AXValueExtract.jsonValue(value) ?? .string(complexTypeTag(of: value))
                    }
                    attrs["_actions"] = .array(element.actionNames.map { .string($0) })
                    attrs["_path"] = .string(path)
                    return .attributes(.object(attrs))
                }

                switch result {
                case .notFound:
                    return ToolResult.error("Element not found")
                case .unreadable:
                    return ToolResult.error("Element found but none of its attributes could be read; the app may be busy or the element was destroyed. Re-run or re-snapshot.")
                case .attributes(let attrs):
                    return ToolResult.json(attrs)
                }
            }
        ))

        registerGetFocusedElement(in: registry)
    }

    static func registerGetFocusedElement(in registry: ToolRegistry) {
        registry.register(.init(
            name: "get_focused_element",
            description: "Report the element holding an application's internal keyboard focus (works in background).",
            inputSchema: ToolSchemas.object(ToolSchemas.appAndPID),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let result = await AXExecutor.app(pid).run { () -> JSONValue in
                    let app = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
                    guard let ref: AXUIElement = app.attribute(kAXFocusedUIElementAttribute) else {
                        return .null
                    }
                    let el = AXElement(ref)
                    var fields: [String: JSONValue] = [
                        "role": .string(el.role ?? "unknown"),
                        "enabled": .bool(el.isEnabled),
                    ]
                    if let t = el.title, !t.isEmpty { fields["title"] = .string(t) }
                    if let id = el.identifier, !id.isEmpty { fields["identifier"] = .string(id) }
                    if let v = el.valueJSON { fields["value"] = v }
                    if let d = el.label, !d.isEmpty { fields["description"] = .string(d) }
                    if let f = el.frame {
                        fields["frame"] = .object([
                            "x": .double(f.origin.x), "y": .double(f.origin.y),
                            "w": .double(f.size.width), "h": .double(f.size.height),
                        ])
                    }
                    if let winTitle = el.enclosingWindow()?.title, !winTitle.isEmpty {
                        fields["window"] = .string(winTitle)
                    }
                    return .object(fields)
                }
                if result.isNull {
                    return ToolResult.error("App has no focused element (nothing holds its internal keyboard focus)")
                }
                return ToolResult.json(result)
            }
        ))
    }

    static func complexTypeTag(of raw: CFTypeRef) -> String {
        let typeID = CFGetTypeID(raw)
        if typeID == CFArrayGetTypeID() {
            let count = CFArrayGetCount((raw as! CFArray))
            return "[array \(count)]"
        }
        if typeID == AXUIElementGetTypeID() {
            return "[axelement]"
        }
        if typeID == AXValueGetTypeID() {
            if AXValueExtract.point(raw) != nil { return "[axvalue point]" }
            if AXValueExtract.size(raw) != nil { return "[axvalue size]" }
            return "[axvalue]"
        }
        let className = CFCopyTypeIDDescription(typeID) as String? ?? "value"
        return "[\(className)]"
    }
}
