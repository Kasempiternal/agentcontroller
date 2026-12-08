import Foundation
import CoreJSON
import MCPServer

struct CapabilityTools {
    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "inspect_capabilities",
            description: "Probe a target (app, pid, url, browser, or simulator udid) and report the resolved backend (ax, cdp, webkit, bpy-lab, bpy-ws, ios-sim).",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.webBrowser,
                [
                    "target": .object([
                        "type": .string("string"),
                        "description": .string("Alias for app/url/udid"),
                    ]),
                    "udid": .object([
                        "type": .string("string"),
                        "description": .string("iOS simulator UDID or 'booted'"),
                    ]),
                ]
            )),
            handler: { args in
                guard let identity = TargetIdentity.from(arguments: args) else {
                    throw ToolError.missingParameter("target")
                }
                if TargetIdentity.isHardwareUDID(identity.raw) {
                    return ToolResult.error(TargetIdentity.hardwareDeviceGuidance(identity.raw))
                }
                let record = await CapabilityProbe.probe(identity)
                return ToolResult.json(record.jsonValue())
            }
        ))

        registry.register(.init(
            name: "run_app_code",
            description: "Run JavaScript on WebKit/CDP (supports both expressions and return/top-level await, full error stacks, 32 KB cap or outputPath) or Python in Blender. Requires per-origin/per-backend consent:true once.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "target": .object([
                        "type": .string("string"),
                        "description": .string("Alias for app"),
                    ]),
                    "code": .object([
                        "type": .string("string"),
                        "description": .string("JavaScript (WebKit/CDP) or Python (Blender) code to execute"),
                    ]),
                    "consent": .object([
                        "type": .string("boolean"),
                        "description": .string("Grant one-time code execution consent for this origin/backend"),
                    ]),
                    "maxOutputBytes": .object([
                        "type": .string("integer"),
                        "description": .string("Maximum serialized output bytes before truncating (default 32768)"),
                        "default": .int(WebJS.defaultMaxOutputBytes),
                    ]),
                    "outputPath": .object([
                        "type": .string("string"),
                        "description": .string("Optional file path to write the full JSON result without truncation"),
                    ]),
                ]
            ), required: ["code"]),
            handler: { args in
                guard let identity = TargetIdentity.from(arguments: args) else {
                    throw ToolError.missingParameter("app")
                }
                guard args?["code"]?.stringValue != nil else {
                    throw ToolError.missingParameter("code")
                }
                if TargetIdentity.isHardwareUDID(identity.raw) {
                    return ToolResult.error(TargetIdentity.hardwareDeviceGuidance(identity.raw))
                }
                let capability = await CapabilityProbe.probe(identity)
                return ToolResult.error(Self.noInProcessBackendMessage(identity: identity, backend: capability.backend.rawValue))
            }
        ))
    }

    static func noInProcessBackendMessage(identity: TargetIdentity, backend: String) -> String {
        var message = "No in-process backend for '\(identity.raw)' (probe backend=\(backend))."
        message += " For native UI use snapshot -> elementId -> run_steps (read_all_text reads page text, click/type_text fill forms)."
        message += " To script a web page, pass browser:'webkit' or a URL on the CDP backend (headless:true for a private browser),"
        message += " or drive Chrome with a debug port; Safari has no script channel, so read and click it through AX."
        return message
    }
}
