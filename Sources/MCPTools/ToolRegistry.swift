import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer
import ScreenCapture

public final class ToolRegistry: MCPToolProvider, @unchecked Sendable {
    public struct ToolDefinition: Sendable {
        public let name: String
        public let description: String
        public let inputSchema: JSONValue
        public let handler: @Sendable (JSONValue?) async throws -> JSONValue
    }

    private var tools: [String: ToolDefinition] = [:]

    /// MCP tool annotations (2025-03-26 spec): canonical v4 read-only set (24 tools).
    /// Matches `contracts/desktop-tools.json`.
    static let readOnlyTools: Set<String> = [
        "assert_not_visible", "assert_value", "assert_visible",
        "check_permissions", "find_elements",
        "get_clipboard", "get_element_attributes", "get_element_tree",
        "get_focused_element", "get_frontmost_app", "get_menu_structure",
        "get_window_bounds", "inspect_capabilities", "list_apps", "list_flows",
        "list_tabs", "list_windows",
        "read_all_text", "read_text", "screenshot_element",
        "screenshot_screen", "screenshot_window", "snapshot",
        "wait_for_element",
    ]

    /// Tools that can lose user data or clobber user-owned state (3 tools).
    static let destructiveTools: Set<String> = [
        "quit_app", "reset_app_state", "set_clipboard",
    ]

    public init() {
        registerAllTools()
    }

    public func register(_ tool: ToolDefinition) {
        tools[tool.name] = tool
    }

    public func instructionsAddendum() -> String? {
        guard let browser = BrowserResolver.systemDefault() else { return nil }
        return "This Mac's default web browser is \(browser.name) (\(browser.bundleId)). " +
            "A web page with no browser named goes there."
    }

    public func listTools() -> [JSONValue] {
        tools.values.sorted(by: { $0.name < $1.name }).map { tool in
            var annotations: [String: JSONValue] = [
                "openWorldHint": .bool(false),
                "destructiveHint": .bool(Self.destructiveTools.contains(tool.name)),
            ]
            if Self.readOnlyTools.contains(tool.name) {
                annotations["readOnlyHint"] = .bool(true)
            }
            let (description, schema) = Self.webKitAdvertised(tool)
            return .object([
                "name": .string(tool.name),
                "description": .string(description),
                "inputSchema": schema,
                "annotations": .object(annotations),
            ])
        }
    }

    /// Every tool in `WebKitRouter.optionAdvertisedTools` (19 tools) automatically advertises
    /// the 9 WebKit options and web browser targeting properties (`url`, `browser`, `headless`)
    /// matching `contracts/desktop-tools.json`, so they cannot drift from what the router reads.
    private static func webKitAdvertised(_ tool: ToolDefinition) -> (String, JSONValue) {
        guard WebKitRouter.optionAdvertisedTools.contains(tool.name) else {
            return (tool.description, tool.inputSchema)
        }
        guard case .object(var schema) = tool.inputSchema,
              case .object(var properties)? = schema["properties"] else {
            return (tool.description, tool.inputSchema)
        }
        for (key, value) in ToolSchemas.webBrowser where properties[key] == nil {
            properties[key] = value
        }
        for (key, value) in ToolSchemas.webKitOptions where properties[key] == nil {
            properties[key] = value
        }
        schema["properties"] = .object(properties)
        return (tool.description, .object(schema))
    }

    public func callTool(name: String, arguments: JSONValue?) async throws -> JSONValue {
        let rawArguments = arguments ?? .object([:])
        guard let tool = tools[name] else {
            return ToolResult.error("Unknown tool: \(name)")
        }

        if FocusGuard.isEnabled {
            if name == "activate_app" {
                return ToolResult.error(FocusGuard.denialMessage(for: "activate_app"))
            }
            if rawArguments["foreground"]?.boolValue == true {
                return ToolResult.error(FocusGuard.denialMessage(for: "foreground:true on \(name)"))
            }
        }
        FocusWatcher.shared.noteDispatch()

        var result: JSONValue
        var notice: String?

        switch try await TargetResolver.resolve(name: name, arguments: rawArguments) {
        case .routedHandle(let ref):
            result = await BackendRouter.dispatch(name: name, arguments: rawArguments, ref: ref)

        case .staleHandle(let message):
            result = ToolResult.error(message)

        case .webkit(let target):
            result = await WebKitRouter.handle(name: name, arguments: rawArguments, target: target)

        case .cdp(let identity, let cdpArgs):
            result = await BackendRouter.dispatchCDP(name: name, arguments: cdpArgs, identity: identity)

        case .failed(let errorResult):
            result = errorResult

        case .native(let nativeArgs, let pageHint, let browserNotice):
            notice = browserNotice
            if let routed = await BackendRouter.dispatch(name: name, arguments: nativeArgs, pageHint: pageHint) {
                result = routed
            } else {
                result = try await tool.handler(nativeArgs)
            }
        }

        if let notice {
            result = ToolResult.appendingNotice(notice, to: result)
        }
        if let incident = FocusWatcher.shared.consumeIncident() {
            result = ToolResult.appendingNotice(incident, to: result)
        }
        return result
    }

    // MARK: - Registration

    private func registerAllTools() {
        AppTools.register(in: self)
        InspectionTools.register(in: self)
        InteractionTools.register(in: self)
        ScrollTools.register(in: self)
        CaptureTools.register(in: self)
        WindowTools.register(in: self)
        MenuTools.register(in: self)
        WaitTools.register(in: self)
        SystemTools.register(in: self)
        AssertTools.register(in: self)
        SnapshotTools.register(in: self)
        ReadTextTools.register(in: self)
        CapabilityTools.register(in: self)
        TabTools.register(in: self)
        FlowTools.register(in: self)
    }
}

// MARK: - Helper to resolve app PID from arguments (app, pid alias, or elementId auto-resolution)

extension JSONValue {
    /// Resolve the explicit `app` or `pid` argument if supplied; returns nil when neither was passed.
    /// Throws `ToolError.appNotFound` if one was passed and did not match a running process.
    func resolveExplicitPID() throws -> pid_t? {
        if let appRaw = self["app"]?.stringOrIntValue, !appRaw.isEmpty {
            guard let pid = AppManager.resolvePID(from: appRaw) else {
                throw ToolError.appNotFound(appRaw)
            }
            FocusWatcher.shared.noteDriven(pid: pid)
            return pid
        }
        if let pidRaw = self["pid"]?.stringOrIntValue, !pidRaw.isEmpty {
            guard let pid = AppManager.resolvePID(from: pidRaw) else {
                throw ToolError.appNotFound("pid \(pidRaw)")
            }
            FocusWatcher.shared.noteDriven(pid: pid)
            return pid
        }
        return nil
    }

    /// Resolve target PID from `app`, `pid` (integer or string alias), or automatically from a
    /// live AX `elementId` handle when `app`/`pid` are omitted.
    func resolvePID() async throws -> pid_t {
        if let explicit = try resolveExplicitPID() {
            return explicit
        }
        if let handleId = self["elementId"]?.stringValue, !handleId.isEmpty {
            if let pid = await HandleRegistry.shared.axPID(for: handleId) {
                FocusWatcher.shared.noteDriven(pid: pid)
                return pid
            }
            throw ToolError.actionFailed(WebPageDriver.staleHandleMessage(handleId))
        }
        throw ToolError.missingParameter("app")
    }
}
