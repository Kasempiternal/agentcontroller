import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer

/// Replayable flows (`run_steps`, `save_flow`, `list_flows`, `run_saved_flow`).
struct FlowTools {
    private static var flowsDirectory: URL { AppSupportPaths.flowsDirectory }

    static func register(in registry: ToolRegistry) {
        registerRunSteps(in: registry)
        registerSaveFlow(in: registry)
        registerListFlows(in: registry)
        registerRunSavedFlow(in: registry)
    }

    // MARK: - run_steps

    private static func registerRunSteps(in registry: ToolRegistry) {
        registry.register(.init(
            name: "run_steps",
            description: "Execute an ordered list of {tool, args} steps in one call. Nested screenshots are omitted by default (includeNestedMedia:true to keep them).",
            inputSchema: ToolSchemas.object([
                "steps": .object([
                    "type": .string("array"),
                    "description": .string("Ordered steps: [{tool, args}]"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "tool": .object(["type": .string("string")]),
                            "args": .object(["type": .string("object")]),
                        ]),
                        "required": .array([.string("tool")]),
                    ]),
                ]),
                "stopOnError": .object([
                    "type": .string("boolean"),
                    "description": .string("Stop at first step returning isError (default true)"),
                    "default": .bool(true),
                ]),
                "includeNestedMedia": .object([
                    "type": .string("boolean"),
                    "description": .string("Include inline base64 screenshots in step outputs (default false)"),
                    "default": .bool(false),
                ]),
            ], required: ["steps"]),
            handler: { args in
                guard let steps = args?["steps"]?.arrayValue else {
                    throw ToolError.missingParameter("steps")
                }
                let stopOnError = args?["stopOnError"]?.boolValue ?? true
                let includeNestedMedia = args?["includeNestedMedia"]?.boolValue ?? false
                return try await runSteps(steps, stopOnError: stopOnError, includeNestedMedia: includeNestedMedia, registry: registry)
            }
        ))
    }

    // MARK: - save_flow

    private static func registerSaveFlow(in registry: ToolRegistry) {
        registry.register(.init(
            name: "save_flow",
            description: "Persist a named list of {tool, args} steps to disk for replay with run_saved_flow.",
            inputSchema: ToolSchemas.object([
                "name": .object(["type": .string("string"), "description": .string("Flow name")]),
                "steps": .object([
                    "type": .string("array"),
                    "description": .string("Ordered steps: [{tool, args}]"),
                    "items": .object(["type": .string("object")]),
                ]),
            ], required: ["name", "steps"]),
            handler: { args in
                guard let name = args?["name"]?.stringValue, !name.isEmpty else {
                    throw ToolError.missingParameter("name")
                }
                guard let steps = args?["steps"]?.arrayValue else {
                    throw ToolError.missingParameter("steps")
                }
                let url = try fileURL(for: name)
                try FileManager.default.createDirectory(at: flowsDirectory, withIntermediateDirectories: true)

                let payload = JSONValue.object(["name": .string(name), "steps": .array(steps)])
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(payload)
                try data.write(to: url, options: .atomic)

                return ToolResult.json(.object([
                    "saved": .bool(true),
                    "name": .string(name),
                    "path": .string(url.path),
                    "steps": .int(steps.count),
                ]))
            }
        ))
    }

    // MARK: - list_flows

    private static func registerListFlows(in registry: ToolRegistry) {
        registry.register(.init(
            name: "list_flows",
            description: "List saved flow names available for run_saved_flow.",
            inputSchema: ToolSchemas.object([:]),
            handler: { _ in
                let dir = flowsDirectory
                let names: [String]
                if let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                    names = contents
                        .filter { $0.pathExtension == "json" }
                        .map { $0.deletingPathExtension().lastPathComponent }
                        .sorted()
                } else {
                    names = []
                }
                return ToolResult.json(.object([
                    "count": .int(names.count),
                    "flows": .array(names.map { .string($0) }),
                ]))
            }
        ))
    }

    // MARK: - run_saved_flow

    private static func registerRunSavedFlow(in registry: ToolRegistry) {
        registry.register(.init(
            name: "run_saved_flow",
            description: "Load and run a saved flow by name using the same engine as run_steps (max nesting depth 4).",
            inputSchema: ToolSchemas.object([
                "name": .object(["type": .string("string"), "description": .string("Saved flow name")]),
                "stopOnError": .object([
                    "type": .string("boolean"),
                    "description": .string("Stop at first step returning isError (default true)"),
                    "default": .bool(true),
                ]),
                "includeNestedMedia": .object([
                    "type": .string("boolean"),
                    "description": .string("Include inline base64 screenshots in step outputs (default false)"),
                    "default": .bool(false),
                ]),
            ], required: ["name"]),
            handler: { args in
                guard let name = args?["name"]?.stringValue, !name.isEmpty else {
                    throw ToolError.missingParameter("name")
                }
                let stopOnError = args?["stopOnError"]?.boolValue ?? true
                let url = try fileURL(for: name)
                guard let data = try? Data(contentsOf: url) else {
                    return ToolResult.error("Flow not found: \(name)")
                }
                let decoded = try JSONDecoder().decode(JSONValue.self, from: data)
                guard let steps = decoded["steps"]?.arrayValue else {
                    return ToolResult.error("Saved flow '\(name)' has no steps array")
                }
                let includeNestedMedia = args?["includeNestedMedia"]?.boolValue ?? false
                return try await runSteps(steps, stopOnError: stopOnError, includeNestedMedia: includeNestedMedia, registry: registry)
            }
        ))
    }

    // MARK: - Engine

    static let maxFlowDepth = 4
    @TaskLocal static var flowDepth = 0

    static func runSteps(
        _ steps: [JSONValue],
        stopOnError: Bool,
        includeNestedMedia: Bool = false,
        registry: ToolRegistry
    ) async throws -> JSONValue {
        guard flowDepth < maxFlowDepth else {
            return ToolResult.error("Flows are nested more than \(maxFlowDepth) levels deep (a flow that runs itself?)")
        }
        return try await $flowDepth.withValue(flowDepth + 1) {
            try await execute(steps, stopOnError: stopOnError, includeNestedMedia: includeNestedMedia, registry: registry)
        }
    }

    private static func execute(
        _ steps: [JSONValue],
        stopOnError: Bool,
        includeNestedMedia: Bool,
        registry: ToolRegistry
    ) async throws -> JSONValue {
        var results: [JSONValue] = []
        var failedAt: Int? = nil

        for (i, step) in steps.enumerated() {
            try Task.checkCancellation()
            guard let toolName = step["tool"]?.stringValue else {
                results.append(stepEntry(
                    tool: .null,
                    result: ToolResult.error("step \(i) missing 'tool'"),
                    includeNestedMedia: includeNestedMedia
                ))
                failedAt = i
                if stopOnError { break } else { continue }
            }
            let stepArgs = step["args"] ?? .object([:])
            let result: JSONValue
            do {
                result = try await registry.callTool(name: toolName, arguments: stepArgs)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                result = ToolResult.error(error.localizedDescription)
            }
            let isError = (result["isError"]?.boolValue) ?? false
            results.append(stepEntry(tool: .string(toolName), result: result, includeNestedMedia: includeNestedMedia))

            if isError {
                failedAt = i
                if stopOnError { break }
            }
        }

        var summary: [String: JSONValue] = [
            "ran": .int(results.count),
            "results": .array(Self.withinBudget(results)),
        ]
        if let failedAt { summary["failedAt"] = .int(failedAt) }
        return ToolResult.json(.object(summary))
    }

    static let replyBudgetChars = 80_000

    /// Enforces `budget` in O(N log N) by truncating largest step payloads first without any
    /// per-step floor that would let many moderate steps exceed total budget.
    static func withinBudget(_ results: [JSONValue], budget: Int = replyBudgetChars) -> [JSONValue] {
        let encoder = JSONEncoder()
        func size(_ value: JSONValue) -> Int { (try? encoder.encode(value))?.count ?? 0 }

        var sizes = results.map(size)
        var total = sizes.reduce(0, +)
        guard total > budget else { return results }

        var trimmed = results
        let order = sizes.indices.sorted { sizes[$0] > sizes[$1] }

        // Pass 1: replace step result payloads largest-first whenever doing so strictly saves bytes.
        for index in order {
            guard total > budget else { break }
            guard case .object(var entry) = trimmed[index] else { continue }
            let originalSize = sizes[index]
            entry["result"] = .object([
                "truncated": .bool(true),
                "approxChars": .int(originalSize),
                "hint": .string("Step output exceeded batch reply budget. Re-run alone with narrower scope or outputPath."),
            ])
            let candidate = JSONValue.object(entry)
            let newSize = size(candidate)
            if newSize < originalSize {
                trimmed[index] = candidate
                sizes[index] = newSize
                total -= (originalSize - newSize)
            }
        }

        // Pass 2: if hundreds of minimal entries still exceed budget, compact further and drop middle entries.
        if total > budget {
            for index in order {
                guard total > budget else { break }
                guard case .object(var entry) = trimmed[index] else { continue }
                let originalSize = sizes[index]
                entry["result"] = .object(["truncated": .bool(true)])
                entry.removeValue(forKey: "notices")
                let candidate = JSONValue.object(entry)
                let newSize = size(candidate)
                if newSize < originalSize {
                    trimmed[index] = candidate
                    sizes[index] = newSize
                    total -= (originalSize - newSize)
                }
            }
        }

        if total > budget, trimmed.count > 2 {
            var kept: [JSONValue] = []
            var used = 0
            let marker = JSONValue.object([
                "tool": .string("_summary"),
                "isError": .bool(false),
                "result": .object(["omittedSteps": .int(0), "truncated": .bool(true)]),
            ])
            let markerReserve = size(marker) + 16
            let lastItem = trimmed.last!
            let lastSize = sizes.last ?? 0
            let limit = max(budget - markerReserve - lastSize, 0)
            for idx in 0..<(trimmed.count - 1) {
                if used + sizes[idx] <= limit {
                    kept.append(trimmed[idx])
                    used += sizes[idx]
                } else {
                    let omitted = (trimmed.count - 1) - idx
                    kept.append(.object([
                        "tool": .string("_summary"),
                        "isError": .bool(false),
                        "result": .object(["omittedSteps": .int(omitted), "truncated": .bool(true)]),
                    ]))
                    break
                }
            }
            kept.append(lastItem)
            return kept
        }

        return trimmed
    }

    private static func stepEntry(tool: JSONValue, result: JSONValue, includeNestedMedia: Bool) -> JSONValue {
        let flat = flattenStepResult(result, includeNestedMedia: includeNestedMedia)
        var entry: [String: JSONValue] = [
            "tool": tool,
            "isError": .bool((result["isError"]?.boolValue) ?? false),
            "result": flat.value,
        ]
        if !flat.notices.isEmpty { entry["notices"] = .array(flat.notices) }
        return .object(entry)
    }

    static func flattenStepResult(_ result: JSONValue, includeNestedMedia: Bool) -> (value: JSONValue, notices: [JSONValue]) {
        guard let items = result["content"]?.arrayValue, let payload = items.first else {
            return (result, [])
        }
        let notices = items.dropFirst().map { item -> JSONValue in
            if item["type"]?.stringValue == "text", let text = item["text"]?.stringValue { return .string(text) }
            return flattenItem(item, includeNestedMedia: includeNestedMedia)
        }
        return (flattenItem(payload, includeNestedMedia: includeNestedMedia), notices)
    }

    private static func flattenItem(_ item: JSONValue, includeNestedMedia: Bool) -> JSONValue {
        switch item["type"]?.stringValue {
        case "image":
            guard !includeNestedMedia else { return item }
            return .object([
                "omitted": .bool(true),
                "kind": .string("image"),
                "mimeType": .string(item["mimeType"]?.stringValue ?? "image"),
                "approxBytes": .int(((item["data"]?.stringValue?.utf8.count ?? 0) * 3) / 4),
            ])
        case "text":
            guard let text = item["text"]?.stringValue else { return item }
            return parsedJSON(text) ?? .string(text)
        default:
            return item
        }
    }

    private static func parsedJSON(_ text: String) -> JSONValue? {
        guard let first = text.utf8.first(where: { $0 != 0x20 && $0 != 0x0A && $0 != 0x09 && $0 != 0x0D }),
              first == UInt8(ascii: "{") || first == UInt8(ascii: "[") else { return nil }
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return nil }
        return JSONValue(foundationObject: object)
    }

    private static func fileURL(for name: String) throws -> URL {
        let sanitized = name.replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "..", with: "_")
        guard !sanitized.isEmpty else { throw ToolError.invalidParameter("name") }
        return flowsDirectory.appendingPathComponent("\(sanitized).json")
    }
}
