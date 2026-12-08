import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer

struct MenuTools {
    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "navigate_menu",
            description: "Navigate and press a menu item by path (e.g. ['File', 'Save As...']) in the background without opening menus on screen. Reports disabled items as errors.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "menuPath": .object([
                        "type": .string("array"),
                        "items": .object(["type": .string("string")]),
                        "description": .string("Menu item path (e.g. ['File', 'Save As...'])"),
                    ]),
                    "foreground": ToolSchemas.foregroundProperty["foreground"]!,
                ]
            ), required: ["menuPath"]),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                guard let pathValues = args?["menuPath"]?.arrayValue else {
                    throw ToolError.missingParameter("menuPath")
                }
                let path = pathValues.compactMap(\.stringValue)
                guard !path.isEmpty else {
                    throw ToolError.invalidParameter("menuPath must not be empty")
                }
                let foreground = args?["foreground"]?.boolValue ?? false

                var activated = false
                if foreground {
                    activated = try await ForegroundInput.activateAndVerify(pid: pid)
                }
                let outcome = try await MenuNavigator.navigateMenu(pid: pid, menuPath: path)
                let readablePath = path.joined(separator: " > ")
                switch outcome {
                case .notFound(let miss):
                    return ToolResult.error("Menu path not found: \(readablePath). \(miss.message)")
                case .pressRefused(let label):
                    return ToolResult.error("Menu item '\(label)' is enabled but refused the press (\(readablePath))")
                case .disabled(let label):
                    return ToolResult.error("Menu item '\(label)' is DISABLED; pressing it would have been a no-op (\(readablePath)). Satisfy its precondition or activate the app for responder-chain items, then retry.")
                case .pressed(let label):
                    return ToolResult.action(success: true, method: "accessibility", extra: [
                        "activated": .bool(activated),
                        "menuPath": .array(path.map { .string($0) }),
                        "item": .string(label),
                    ])
                }
            }
        ))

        registry.register(.init(
            name: "get_menu_structure",
            description: "Return the menu bar hierarchy for a running application.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "maxDepth": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum menu depth (default 3)"),
                        "default": .int(3),
                    ]),
                    "maxItems": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum total menu items returned (default 500)"),
                        "default": .int(500),
                    ]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let maxDepth = args?["maxDepth"]?.intValue ?? 3
                let maxItems = args?["maxItems"]?.intValue ?? 500
                let structure = await AXExecutor.app(pid).run {
                    MenuNavigator.getMenuStructure(pid: pid, maxDepth: maxDepth, maxNodes: maxItems)
                }
                return ToolResult.json(structure)
            }
        ))
    }
}
