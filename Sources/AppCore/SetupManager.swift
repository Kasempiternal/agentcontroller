import CoreJSON
import Darwin
import Foundation

/// Owns `~/.agentcontroller/` layout, atomic `0600` endpoint publication, and
/// bundle-to-home staging for the compiled CLI, Claude/Antigravity kits, and iOS server.
public struct SetupManager: Sendable {
    public let baseDir: URL
    public let bundleContents: URL

    public static let shared = SetupManager()

    public init(
        baseDir: URL = AgentControllerPaths.baseDir(),
        bundleContents: URL = Bundle.main.bundleURL.appendingPathComponent("Contents", isDirectory: true)
    ) {
        self.baseDir = baseDir
        self.bundleContents = bundleContents
    }

    public var endpointFile: URL { baseDir.appendingPathComponent("mcp-endpoint.json") }
    public var cliBinary: URL { baseDir.appendingPathComponent("bin/agentcontroller") }
    public var claudeKitDir: URL { baseDir.appendingPathComponent("claude", isDirectory: true) }
    public var antigravityKitDir: URL { baseDir.appendingPathComponent("antigravity", isDirectory: true) }
    public var iosServerDir: URL { baseDir.appendingPathComponent("ios-server", isDirectory: true) }

    public static var claudeSetupCommand: String { "\(AgentControllerPaths.cliBinary().path) install-claude" }
    public static var antigravitySetupCommand: String { "\(AgentControllerPaths.cliBinary().path) install-antigravity" }

    public enum ClientIntegration: String, CaseIterable, Sendable {
        case antigravity
        case claudeCode

        public var displayName: String {
            switch self {
            case .antigravity: return "Antigravity"
            case .claudeCode: return "Claude Code"
            }
        }
    }

    public struct ClientStatus: Equatable, Sendable {
        public let desktopRegistered: Bool
        public let iosRegistered: Bool
        public let kitConfigured: Bool

        public var isConnected: Bool { desktopRegistered && kitConfigured }

        public init(desktopRegistered: Bool, iosRegistered: Bool, kitConfigured: Bool = true) {
            self.desktopRegistered = desktopRegistered
            self.iosRegistered = iosRegistered
            self.kitConfigured = kitConfigured
        }
    }

    public struct InstallOutcome: Equatable, Sendable {
        public let succeeded: Bool
        public let summary: String

        public init(succeeded: Bool, summary: String) {
            self.succeeded = succeeded
            self.summary = summary
        }
    }

    /// Inspects Antigravity (`~/.gemini/config/{mcp_config.json,hooks.json,rules/agentcontroller-autonomy.md}`)
    /// or Claude Code (`~/.claude.json`, `~/.claude/settings.json`, skill) to determine whether
    /// the v4 desktop/iOS MCP servers and autonomy kit are registered and enabled.
    public func clientStatus(
        for client: ClientIntegration,
        homeDir: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> ClientStatus {
        let configURL: URL
        switch client {
        case .antigravity:
            configURL = homeDir.appendingPathComponent(".gemini/config/mcp_config.json")
        case .claudeCode:
            configURL = homeDir.appendingPathComponent(".claude.json")
        }
        let kitOK = Self.kitInstalled(for: client, homeDir: homeDir)
        guard let root = Self.readJSONObject(at: configURL, context: "clientStatus(\(client.rawValue))"),
              let servers = root["mcpServers"] as? [String: Any] else {
            return ClientStatus(desktopRegistered: false, iosRegistered: false, kitConfigured: kitOK)
        }

        let expectedCLI = cliBinary.path
        let expectedIOS = iosServerDir.appendingPathComponent("dist/cli.js").path

        let desktopOK = Self.entryMatches(
            servers["agentcontroller"] as? [String: Any],
            command: expectedCLI,
            requiredArgs: ["mcp"]
        )
        let iosOK = Self.entryMatches(
            servers["agentcontroller-ios"] as? [String: Any],
            command: "node",
            requiredArgs: [expectedIOS]
        )
        return ClientStatus(desktopRegistered: desktopOK, iosRegistered: iosOK, kitConfigured: kitOK)
    }

    private static func readJSONObject(at url: URL, context: String) -> [String: Any]? {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch let err as NSError where err.domain == NSCocoaErrorDomain && err.code == NSFileReadNoSuchFileError {
            return nil
        } catch let err as NSError where err.domain == NSPOSIXErrorDomain && err.code == Int(ENOENT) {
            return nil
        } catch {
            Self.logError(context, error)
            return nil
        }
        do {
            guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                Self.logError(context, CocoaError(.propertyListReadCorrupt))
                return nil
            }
            return object
        } catch {
            Self.logError(context, error)
            return nil
        }
    }

    private static func kitInstalled(for client: ClientIntegration, homeDir: URL) -> Bool {
        let fm = FileManager.default
        switch client {
        case .antigravity:
            let ruleURL = homeDir.appendingPathComponent(".gemini/config/rules/agentcontroller-autonomy.md")
            let hooksURL = homeDir.appendingPathComponent(".gemini/config/hooks.json")
            guard fm.fileExists(atPath: ruleURL.path),
                  let hooksRoot = readJSONObject(at: hooksURL, context: "clientStatus(antigravity.hooks)"),
                  let group = hooksRoot["agentcontroller-focus-guard"] as? [String: Any],
                  let pre = group["PreToolUse"] as? [[String: Any]], !pre.isEmpty else {
                return false
            }
            return true
        case .claudeCode:
            let skillURL = homeDir.appendingPathComponent(".claude/skills/agentcontroller/SKILL.md")
            let settingsURL = homeDir.appendingPathComponent(".claude/settings.json")
            guard fm.fileExists(atPath: skillURL.path),
                  let settings = readJSONObject(at: settingsURL, context: "clientStatus(claude.settings)"),
                  let hooks = settings["hooks"] as? [String: Any],
                  let pre = hooks["PreToolUse"] as? [[String: Any]] else {
                return false
            }
            return pre.contains { entry in
                let list = entry["hooks"] as? [[String: Any]] ?? []
                return list.contains { ($0["command"] as? String)?.contains("focus-guard.py") == true }
            }
        }
    }

    private static func entryMatches(_ entry: [String: Any]?, command: String, requiredArgs: [String]) -> Bool {
        guard let entry else { return false }
        if let disabled = entry["disabled"] as? Bool, disabled { return false }
        guard let cmd = entry["command"] as? String, cmd == command else { return false }
        let args = entry["args"] as? [String] ?? []
        return args == requiredArgs
    }

    public func installerScript(for client: ClientIntegration) -> URL? {
        let fm = FileManager.default
        let candidates: [URL]
        switch client {
        case .antigravity:
            candidates = [
                antigravityKitDir.appendingPathComponent("install.sh"),
                bundleContents.appendingPathComponent("Resources/antigravity/install.sh"),
            ]
        case .claudeCode:
            candidates = [
                claudeKitDir.appendingPathComponent("install.sh"),
                bundleContents.appendingPathComponent("Resources/claude/install.sh"),
            ]
        }
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    /// Runs the staged Antigravity or Claude Code setup script off the main thread.
    public func runInstaller(for client: ClientIntegration) async -> InstallOutcome {
        guard let script = installerScript(for: client) else {
            return InstallOutcome(succeeded: false, summary: "Installer kit not staged yet. Relaunch AgentController.")
        }
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/bin/bash")
                proc.arguments = [script.path]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = pipe
                do {
                    try proc.run()
                    // Drain stdout/stderr pipe before waiting for exit so >64 KiB output cannot deadlock.
                    let raw = pipe.fileHandleForReading.readDataToEndOfFile()
                    proc.waitUntilExit()
                    let text = String(data: raw, encoding: .utf8) ?? ""
                    let cleanLines = text
                        .replacingOccurrences(of: #"\x1B\[[0-9;]*m"#, with: "", options: .regularExpression)
                        .split(separator: "\n")
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .filter { !$0.isEmpty }
                    if proc.terminationStatus == 0 {
                        continuation.resume(returning: InstallOutcome(
                            succeeded: true,
                            summary: "\(client.displayName) synced. Restart open sessions to load v4."
                        ))
                    } else {
                        let tail = cleanLines.last ?? "Installer exited with status \(proc.terminationStatus)."
                        continuation.resume(returning: InstallOutcome(succeeded: false, summary: tail))
                    }
                } catch {
                    continuation.resume(returning: InstallOutcome(
                        succeeded: false,
                        summary: "Failed to launch installer: \(error.localizedDescription)"
                    ))
                }
            }
        }
    }

    /// What an MCP client runs to reach this app. In v4, compiled `agentcontroller mcp` is the sole bridge.
    public struct MCPLaunch: Equatable, Sendable {
        public let command: String
        public let args: [String]

        public init(command: String, args: [String]) {
            self.command = command
            self.args = args
        }
    }

    public static var mcpLaunch: MCPLaunch {
        MCPLaunch(command: AgentControllerPaths.cliBinary().path, args: ["mcp"])
    }

    public static func setup() {
        shared.setup()
    }

    public func setup() {
        createDirectories()
        // Stage bundled CLI, integration kits, and iOS server off the main thread so startup
        // never performs synchronous binary reads on MainActor.
        let manager = self
        DispatchQueue.global(qos: .utility).async {
            manager.installBundledCLI()
            manager.installBundledClaudeKit()
            manager.installBundledAntigravityKit()
            manager.installBundledIOSServer()
        }
    }

    /// Replaces the compiled CLI binary atomically via `Darwin.rename` so active `agentcontroller mcp`
    /// bridge sessions never have their Mach-O overwritten in place (which invalidates code signatures).
    public func installBundledCLI() {
        let bundled = bundleContents.appendingPathComponent("Helpers/agentcontroller")
        let fm = FileManager.default
        guard fm.fileExists(atPath: bundled.path) else { return }
        do {
            let bundledData = try Data(contentsOf: bundled)
            if let existing = try? Data(contentsOf: cliBinary), existing == bundledData {
                return
            }
            try AgentControllerPaths.writeAtomic(bundledData, to: cliBinary, permissions: 0o755)
        } catch {
            Self.logError("installBundledCLI", error)
        }
    }

    public func installBundledClaudeKit() {
        let bundled = bundleContents.appendingPathComponent("Resources/claude", isDirectory: true)
        guard FileManager.default.fileExists(atPath: bundled.path) else { return }
        replaceDirectory(
            claudeKitDir,
            with: bundled,
            unlessSame: "install.sh", "CLAUDE-block.md", "focus-guard.py", "skills/agentcontroller/SKILL.md"
        )
    }

    public func installBundledAntigravityKit() {
        let bundled = bundleContents.appendingPathComponent("Resources/antigravity", isDirectory: true)
        guard FileManager.default.fileExists(atPath: bundled.path) else { return }
        replaceDirectory(antigravityKitDir, with: bundled, unlessSame: "install.sh", "autonomy-rule.md")
    }

    public func installBundledIOSServer() {
        let bundled = bundleContents.appendingPathComponent("Resources/ios-server", isDirectory: true)
        guard FileManager.default.fileExists(atPath: bundled.path) else { return }
        replaceDirectory(iosServerDir, with: bundled, unlessSame: ".bundle-stamp")
    }

    public func replaceDirectory(_ target: URL, with source: URL, unlessSame markers: String...) {
        let fm = FileManager.default
        let same = !markers.isEmpty && markers.allSatisfy { marker in
            let a = try? Data(contentsOf: source.appendingPathComponent(marker))
            let b = try? Data(contentsOf: target.appendingPathComponent(marker))
            return a != nil && a == b
        }
        guard !same else { return }

        let suffix = "\(getpid()).\(UUID().uuidString.prefix(8))"
        let staged = baseDir.appendingPathComponent(".\(target.lastPathComponent).new.\(suffix)")
        let old = baseDir.appendingPathComponent(".\(target.lastPathComponent).old.\(suffix)")
        do {
            try fm.createDirectory(at: baseDir, withIntermediateDirectories: true)
            if fm.fileExists(atPath: staged.path) { try fm.removeItem(at: staged) }
            if fm.fileExists(atPath: old.path) { try fm.removeItem(at: old) }
            try fm.copyItem(at: source, to: staged)
            if fm.fileExists(atPath: target.path) {
                if Darwin.rename(target.path, old.path) != 0 {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            if Darwin.rename(staged.path, target.path) != 0 {
                let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                if fm.fileExists(atPath: old.path) {
                    _ = Darwin.rename(old.path, target.path)
                }
                throw err
            }
            if fm.fileExists(atPath: old.path) {
                try? fm.removeItem(at: old)
            }
            setPermissions(target, 0o700)
        } catch {
            try? fm.removeItem(at: staged)
            Self.logError("replaceDirectory(\(target.lastPathComponent))", error)
        }
    }

    public static func writeEndpoint(port: UInt16, token: String, pid: pid_t = getpid()) {
        shared.writeEndpoint(port: port, token: token, pid: pid)
    }

    public func writeEndpoint(port: UInt16, token: String, pid: pid_t = getpid()) {
        createDirectories()
        let record = EndpointRecord(port: port, token: token, pid: pid)
        do {
            try AgentControllerPaths.writeEndpoint(record, to: endpointFile)
        } catch {
            Self.logError("writeEndpoint", error)
        }
    }

    /// Removes `mcp-endpoint.json` only while it still carries `token`.
    /// Prevents a quitting older instance from deleting a newly launched instance's endpoint.
    public static func removeEndpointFiles(ifOwnedBy token: String?) {
        shared.removeEndpointFiles(ifOwnedBy: token)
    }

    public func removeEndpointFiles(ifOwnedBy token: String?) {
        guard let token,
              let current = AgentControllerPaths.readEndpoint(from: endpointFile),
              current.token == token else { return }
        do {
            try FileManager.default.removeItem(at: endpointFile)
        } catch {
            Self.logError("removeEndpointFiles", error)
        }
    }

    public func createDirectories() {
        do {
            try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
            setPermissions(baseDir, 0o700)
        } catch {
            Self.logError("createDirectories", error)
        }
    }

    private func setPermissions(_ url: URL, _ perms: Int) {
        do {
            try FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: url.path)
        } catch {
            Self.logError("chmod(\(url.lastPathComponent))", error)
        }
    }

    private static func logError(_ context: String, _ error: Error) {
        let line = "AgentController SetupManager[\(context)]: \(error.localizedDescription)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
