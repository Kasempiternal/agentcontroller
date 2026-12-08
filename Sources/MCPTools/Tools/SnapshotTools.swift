import Foundation
import ApplicationServices
import AccessibilityEngine
import CoreJSON
import MCPServer

/// Stable-handle screen snapshot. Walks the focused window once, caches live AXElement refs
/// in `HandleRegistry` / `ElementHandleStore`, and returns a compact flat list of elements
/// with monotonic `eN` handles.
struct SnapshotTools {
    enum WalkRoot: String, Sendable {
        case focusedWindow
        case firstWindow
        case application
    }

    private static let interactiveRoles: Set<String> = [
        "AXButton", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton",
        "AXPopUpButton", "AXMenuButton", "AXMenuItem", "AXLink", "AXSlider",
        "AXStepper", "AXTab", "AXTabGroup", "AXComboBox", "AXDisclosureTriangle",
        "AXIncrementor", "AXSegmentedControl", "AXColorWell", "AXSwitch",
    ]

    private static let incidentalActions: Set<String> = [
        "AXShowMenu", "AXScrollToVisible", "AXShowDefaultUI", "AXShowAlternateUI", "AXRaise",
    ]

    private static let maxNodes = 6_000
    static let defaultMaxElements = 300

    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "snapshot",
            description: "Snapshot a native app, web page (Safari/Chrome/WebKit), Blender scene, or simulator into a compact flat list of elements with stable eN elementId handles. Auto-routes to the right backend.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "mode": .object([
                        "type": .string("string"),
                        "enum": .array([.string("interactive"), .string("all")]),
                        "default": .string("interactive"),
                        "description": .string("'interactive' (controls only, default) or 'all' (every visible element)"),
                    ]),
                    "maxDepth": .object([
                        "type": .string("integer"),
                        "default": .int(12),
                        "description": .string("Maximum AX tree depth to walk (default 12; 40 for AX browsers)"),
                    ]),
                    "maxElements": .object([
                        "type": .string("integer"),
                        "default": .int(defaultMaxElements),
                        "description": .string("Cap on returned elements (default 300)"),
                    ]),
                    "windowIndex": .object([
                        "type": .string("integer"),
                        "description": .string("Optional 0-based window index for native targets"),
                    ]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let interactiveOnly = try SearchScope.parseSnapshotMode(args)
                let isBrowser = args?["app"]?.stringValue.map(BrowserResolver.isBrowserName) ?? false
                let maxDepth = args?["maxDepth"]?.intValue ?? (isBrowser ? 40 : 12)
                let maxElements = max(1, args?["maxElements"]?.intValue ?? defaultMaxElements)
                let windowIndex = args?["windowIndex"]?.intValue

                let walk: (root: WalkRoot, kept: [Kept], matched: Int) = await AXExecutor.app(pid).run {
                    let app = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
                    let (root, kind): (AXElement, WalkRoot)
                    if let windowIndex {
                        let windows = app.windows
                        if windows.indices.contains(windowIndex) {
                            (root, kind) = (windows[windowIndex], .firstWindow)
                        } else {
                            (root, kind) = (app, .application)
                        }
                    } else if let standIn = SafariWindows.agentStandIn(of: app, pid: pid) {
                        (root, kind) = (standIn, .focusedWindow)
                    } else if let focused = app.focusedWindow {
                        (root, kind) = (focused, .focusedWindow)
                    } else if let first = app.windows.first {
                        (root, kind) = (first, .firstWindow)
                    } else {
                        (root, kind) = (app, .application)
                    }
                    let (kept, matched) = collect(
                        root: root,
                        interactiveOnly: interactiveOnly,
                        maxDepth: maxDepth,
                        maxElements: maxElements
                    )
                    return (kind, kept, matched)
                }
                let truncated = walk.matched > maxElements

                let ids = await HandleRegistry.shared.replaceAX(
                    with: walk.kept.map(\.element),
                    fingerprints: walk.kept.map(\.fingerprint),
                    pid: pid
                )
                let items: [JSONValue] = zip(ids, walk.kept).map { id, kept in
                    var fields = kept.fields
                    fields["id"] = .string(id)
                    return .object(fields)
                }

                var payload: [String: JSONValue] = [
                    "backend": .string("ax"),
                    "mode": .string(interactiveOnly ? "interactive" : "all"),
                    "count": .int(items.count),
                    "root": .string(walk.root.rawValue),
                    "elements": .array(items),
                ]
                if truncated {
                    payload["truncated"] = .bool(true)
                    payload["matched"] = .int(walk.matched)
                    payload["hint"] = .string("Showing the first \(maxElements) of \(walk.matched) elements in tree order. Use find_elements with labelContains/role to target something specific, or raise maxElements.")
                }
                if walk.root == .application {
                    payload["warning"] = .string("No AX-reachable window for this app, so the walk started at the application element and these elements are its MENU BAR, not window content. Check list_windows for the real window list; switch to that app's Space or use activate_app to snapshot its content.")
                }
                return ToolResult.json(.object(payload))
            }
        ))
    }

    private struct Kept: Sendable {
        let element: AXElement
        let fingerprint: AXElementFingerprint
        let fields: [String: JSONValue]
    }

    private static let traversalAttributes: [String] = [
        kAXRoleAttribute as String,
        kAXChildrenAttribute as String,
    ]

    private static let detailAttributes: [String] = [
        kAXTitleAttribute as String,
        kAXDescriptionAttribute as String,
        kAXValueAttribute as String,
        kAXIdentifierAttribute as String,
        kAXEnabledAttribute as String,
        kAXPositionAttribute as String,
        kAXSizeAttribute as String,
    ]

    private static func collect(
        root: AXElement,
        interactiveOnly: Bool,
        maxDepth: Int,
        maxElements: Int
    ) -> (kept: [Kept], matched: Int) {
        var kept: [Kept] = []
        var matched = 0
        var queue: [(AXElement, Int)] = [(root, 0)]
        var head = 0
        var visited = Set<Int>()
        var nodes = 0

        while head < queue.count && nodes < maxNodes {
            let (el, depth) = queue[head]
            head += 1
            if !visited.insert(Int(bitPattern: CFHash(el.ref))).inserted { continue }
            nodes += 1

            let describeNow = !interactiveOnly && kept.count < maxElements
            var attrs = el.readAttributes(describeNow ? traversalAttributes + detailAttributes : traversalAttributes)

            if depth > 0 || !interactiveOnly {
                if !interactiveOnly || (!attrs.isEmpty && qualifies(
                    role: attrs[kAXRoleAttribute as String] as? String,
                    actions: el.actionNames
                )) {
                    matched += 1
                    if kept.count < maxElements {
                        if !describeNow {
                            attrs.merge(el.readAttributes(detailAttributes)) { current, _ in current }
                        }
                        kept.append(Kept(
                            element: el,
                            fingerprint: AXElementFingerprint(attributes: attrs),
                            fields: descriptorFields(from: attrs)
                        ))
                    }
                }
            }

            if depth < maxDepth {
                for child in AXElement.elements(fromCFArray: attrs[kAXChildrenAttribute as String]) {
                    queue.append((child, depth + 1))
                }
            }
        }
        return (kept, matched)
    }

    static func qualifies(role: String?, actions: @autoclosure () -> [String]) -> Bool {
        if let role, interactiveRoles.contains(role) { return true }
        return actions().contains { !incidentalActions.contains($0) }
    }

    static func descriptorFields(from attrs: [String: CFTypeRef]) -> [String: JSONValue] {
        var fields: [String: JSONValue] = [
            "role": .string((attrs[kAXRoleAttribute as String] as? String) ?? "unknown"),
            "enabled": .bool((attrs[kAXEnabledAttribute as String] as? Bool) ?? true),
        ]
        if let label = label(from: attrs) { fields["label"] = .string(label) }
        if let origin = AXValueExtract.point(attrs[kAXPositionAttribute as String]),
           let size = AXValueExtract.size(attrs[kAXSizeAttribute as String]) {
            fields["frame"] = .object([
                "x": .double(origin.x), "y": .double(origin.y),
                "w": .double(size.width), "h": .double(size.height),
            ])
        }
        return fields
    }

    static func label(from attrs: [String: CFTypeRef]) -> String? {
        if let title = attrs[kAXTitleAttribute as String] as? String, !title.isEmpty { return title }
        if let text = attrs[kAXDescriptionAttribute as String] as? String, !text.isEmpty { return text }
        if let value = AssertTools.stringFor(AXValueExtract.jsonValue(attrs[kAXValueAttribute as String])),
           !value.isEmpty { return value }
        if let id = attrs[kAXIdentifierAttribute as String] as? String, !id.isEmpty { return id }
        return nil
    }
}
