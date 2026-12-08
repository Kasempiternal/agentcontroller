import Foundation
import AccessibilityEngine
import CoreJSON

/// Shared refusal error for caller/capability rejections that do not cast doubt on backend health.
struct Refusal: Error, LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

/// Shared polling primitive. Always runs at least one probe (even when `timeout <= 0`),
/// checks `Task.isCancelled`, and routes sleeps through `AXExecutor.pause` so huge agent-supplied
/// timeouts never trap `Duration`.
enum Polling {
    struct Result<Value: Sendable>: Sendable {
        let value: Value
        let satisfied: Bool
        let elapsed: TimeInterval
    }

    static func until<Value: Sendable>(
        timeout: TimeInterval,
        interval: TimeInterval = 0.5,
        minInterval: TimeInterval = 0.05,
        probe: () async throws -> (value: Value, satisfied: Bool)
    ) async throws -> Result<Value> {
        let clampedTimeout = timeout.isFinite ? min(max(timeout, 0), 300) : 0
        let clampedInterval = interval.isFinite ? max(interval, minInterval) : minInterval
        let started = Date()
        while true {
            try Task.checkCancellation()
            let tick = try await probe()
            let elapsed = Date().timeIntervalSince(started)
            if tick.satisfied || elapsed >= clampedTimeout {
                return Result(value: tick.value, satisfied: tick.satisfied, elapsed: elapsed)
            }
            let remaining = max(clampedTimeout - elapsed, minInterval)
            try await AXExecutor.pause(min(clampedInterval, remaining))
        }
    }
}

/// Single authoritative Application Support directory builder for MCPTools persisted state
/// (`flows/`, `code-exec-consent.json`).
enum AppSupportPaths {
    static var root: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("AgentController", isDirectory: true)
    }

    static var flowsDirectory: URL {
        root.appendingPathComponent("flows", isDirectory: true)
    }

    static var codeExecConsentFile: URL {
        if let override = ProcessInfo.processInfo.environment["AGENTCONTROLLER_CONSENT_PATH"],
           !override.isEmpty {
            return URL(fileURLWithPath: override)
        }
        return root.appendingPathComponent("code-exec-consent.json")
    }
}
