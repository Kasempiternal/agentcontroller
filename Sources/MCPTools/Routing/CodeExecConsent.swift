import Foundation
import os
import CoreJSON
#if canImport(Darwin)
import Darwin
#endif

/// Persisted, lock-protected opt-in for `run_app_code`.
/// Web code execution is scoped per origin (`<backend>:<scheme>://<host>[:<port>]`) so
/// granting consent on a local dev server never grants permanent JS RCE across every site.
/// Blender (`bpy`) stays scoped by backend key.
public final class CodeExecConsent: Sendable {
    public static let shared = CodeExecConsent()
    private let lock = OSAllocatedUnfairLock()

    public init() {}

    public func fileURL() -> URL {
        AppSupportPaths.codeExecConsentFile
    }

    /// Build a canonical consent key. For web backends (`webkit`, `cdp`), scopes to
    /// scheme+host+port, `file`, `data`, `about`, or `unknown` (never collapsing to bare `backend`).
    /// Non-web backends (`bpy`) stay scoped by backend name.
    public static func scopeKey(backend: String, urlString: String?) -> String {
        let lowerBackend = backend.lowercased()
        guard lowerBackend == "webkit" || lowerBackend == "cdp" else {
            return backend
        }
        guard let urlString, !urlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              let url = URL(string: urlString) else {
            return "\(lowerBackend):unknown"
        }
        let scheme = (url.scheme ?? "").lowercased()
        if scheme == "http" || scheme == "https" {
            let host = (url.host ?? "").lowercased()
            guard !host.isEmpty else { return "\(lowerBackend):unknown" }
            if let port = url.port,
               !((scheme == "http" && port == 80) || (scheme == "https" && port == 443)) {
                return "\(lowerBackend):\(scheme)://\(host):\(port)"
            }
            return "\(lowerBackend):\(scheme)://\(host)"
        }
        if scheme == "file" {
            return "\(lowerBackend):file"
        }
        if scheme == "data" {
            return "\(lowerBackend):data"
        }
        if scheme == "about" {
            return "\(lowerBackend):about"
        }
        return scheme.isEmpty ? "\(lowerBackend):unknown" : "\(lowerBackend):\(scheme)"
    }

    public func isGranted(_ scope: String) -> Bool {
        lock.withLock { readLocked().contains(scope) }
    }

    public func grant(_ scope: String) {
        do {
            try persistGrant(scope)
        } catch {
            fputs("AgentController: failed to persist code execution consent: \(error.localizedDescription)\n", stderr)
        }
    }

    public func granted() -> Set<String> {
        lock.withLock { readLocked() }
    }

    /// Single consent gate shared across WebKit, CDP, and Blender `run_app_code`.
    func require(backend: String, urlString: String? = nil, arguments: JSONValue, detail: String) throws {
        let key = Self.scopeKey(backend: backend, urlString: urlString)
        if isGranted(key) { return }
        if arguments["consent"]?.boolValue == true {
            try persistGrant(key)
            return
        }
        let scopeHint = key == backend ? "this backend (\(backend))" : "origin '\(key)'"
        throw Refusal(
            message: "Code execution (\(detail)) requires consent:true once for \(scopeHint). This runs inside the target app."
        )
    }

    private func persistGrant(_ scope: String) throws {
        try lock.withLock {
            var set = readLocked()
            set.insert(scope)
            try writeLocked(set)
        }
    }

    private func readLocked() -> Set<String> {
        let url = fileURL()
        guard let data = try? Data(contentsOf: url),
              let json = try? JSONDecoder().decode(JSONValue.self, from: data),
              let list = json["granted"]?.arrayValue else {
            return []
        }
        return Set(list.compactMap(\.stringValue))
    }

    private func writeLocked(_ set: Set<String>) throws {
        let url = fileURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let payload = JSONValue.object([
            "granted": .array(set.sorted().map { .string($0) }),
        ])
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(payload)
        try data.write(to: url, options: .atomic)
    }
}
