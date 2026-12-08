import AppKit
import ApplicationServices
import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer

struct WaitTools {
    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "wait_for_element",
            description: "Poll until an element matching the selector appears or timeout seconds elapse. Returns {found:true, ...} or {found:false, elapsed}.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "timeout": .object(["type": .string("number"), "description": .string("Timeout in seconds (default 10)"), "default": .int(10)]),
                    "pollInterval": .object(["type": .string("number"), "description": .string("Poll interval in seconds (default 0.5)"), "default": .double(0.5)]),
                    "scope": SelectorSchema.scopeProperty(default: "app"),
                ]
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                try SearchScope.validate(args)
                let timeout = args?["timeout"]?.doubleValue ?? 10.0
                let pollInterval = args?["pollInterval"]?.doubleValue ?? 0.5
                let criteria = AXElementSearchCriteria(from: args, maxResults: 1)
                if let problem = AssertTools.selectorProblem(tool: "wait_for_element", args: args, criteria: criteria) {
                    return ToolResult.error(problem)
                }

                struct Hit: Sendable {
                    let path: String
                    let role: String
                    let title: String?
                }
                enum Tick: Sendable {
                    case appExited
                    case found(Hit)
                    case missing
                }

                let result = try await Polling.until(timeout: timeout, interval: pollInterval) {
                    if NSRunningApplication(processIdentifier: pid) == nil {
                        return (Tick.appExited, true)
                    }
                    let hit = await AXExecutor.app(pid).run { () -> Hit? in
                        let root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                        guard let r = AXElementSearch.find(root: root, criteria: criteria).first else { return nil }
                        let a = r.element.readAttributes([kAXRoleAttribute, kAXTitleAttribute])
                        return Hit(
                            path: r.path,
                            role: (a[kAXRoleAttribute] as? String) ?? "unknown",
                            title: a[kAXTitleAttribute] as? String
                        )
                    }
                    if let hit { return (Tick.found(hit), true) }
                    return (Tick.missing, false)
                }

                switch result.value {
                case .appExited:
                    return ToolResult.error("App is no longer running (pid \(pid))")
                case .found(let hit):
                    var fields: [String: JSONValue] = [
                        "found": .bool(true),
                        "elapsed": .double(result.elapsed),
                        "path": .string(hit.path),
                        "role": .string(hit.role),
                        "backend": .string("ax"),
                    ]
                    if let t = hit.title { fields["title"] = .string(t) }
                    return ToolResult.json(.object(fields))
                case .missing:
                    return ToolResult.json(.object([
                        "found": .bool(false),
                        "elapsed": .double(result.elapsed),
                        "message": .string("Element not found within \(timeout)s timeout"),
                        "backend": .string("ax"),
                    ]))
                }
            }
        ))
    }
}
