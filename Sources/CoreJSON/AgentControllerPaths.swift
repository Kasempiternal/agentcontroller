import Darwin
import Foundation

/// Atomic endpoint metadata published by the menu-bar app and read by CLI/MCP bridges.
public struct EndpointRecord: Codable, Equatable, Sendable {
    public let port: UInt16
    public let token: String
    public let pid: pid_t

    public init(port: UInt16, token: String, pid: pid_t) {
        self.port = port
        self.token = token
        self.pid = pid
    }

    public var isValid: Bool {
        port > 0 && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// Single source of truth for AgentController runtime directories, bundle assets,
/// and atomic `0600` endpoint publication. Shared by `AppCore`, `CLICore`, and `CLI`.
public enum AgentControllerPaths {
    public static let bundleID = "izotz.agentcontroller"
    public static let executableSuffix = "/AgentController.app/Contents/MacOS/AgentController"

    public static func baseDir(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        home.appendingPathComponent(".agentcontroller", isDirectory: true)
    }

    /// Canonical v4 atomic JSON endpoint file (`{port, token, pid}`, mode `0600`).
    public static func endpointFile(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        baseDir(home: home).appendingPathComponent("mcp-endpoint.json")
    }

    public static func cliBinary(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        baseDir(home: home).appendingPathComponent("bin/agentcontroller")
    }

    public static func claudeKitDir(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        baseDir(home: home).appendingPathComponent("claude", isDirectory: true)
    }

    public static func antigravityKitDir(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        baseDir(home: home).appendingPathComponent("antigravity", isDirectory: true)
    }

    public static func iosServerDir(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        baseDir(home: home).appendingPathComponent("ios-server", isDirectory: true)
    }

    public static func launchLockPath(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> String {
        baseDir(home: home).appendingPathComponent(".launch.lock").path
    }

    public static func installedAppPaths(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [String] {
        [
            "/Applications/AgentController.app",
            home.appendingPathComponent("Applications/AgentController.app").path,
        ]
    }

    /// Writes `data` to a unique hidden temp file in the destination directory with
    /// `permissions` applied BEFORE atomically renaming into place via `Darwin.rename`.
    /// Readers never observe a partial write or a world-readable window.
    public static func writeAtomic(_ data: Data, to destination: URL, permissions: Int = 0o600) throws {
        let fm = FileManager.default
        let dir = destination.deletingLastPathComponent()
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        let staged = dir.appendingPathComponent(".\(destination.lastPathComponent).tmp.\(getpid()).\(UUID().uuidString)")
        let fd = Darwin.open(staged.path, O_WRONLY | O_CREAT | O_EXCL, mode_t(permissions))
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var closed = false
        defer {
            if !closed { _ = Darwin.close(fd) }
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let written = Darwin.write(fd, base + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    let err = POSIXErrorCode(rawValue: errno) ?? .EIO
                    _ = Darwin.close(fd)
                    closed = true
                    _ = Darwin.unlink(staged.path)
                    throw POSIXError(err)
                }
                offset += written
            }
        }
        _ = Darwin.fchmod(fd, mode_t(permissions))
        if Darwin.close(fd) != 0 {
            closed = true
            let err = POSIXErrorCode(rawValue: errno) ?? .EIO
            _ = Darwin.unlink(staged.path)
            throw POSIXError(err)
        }
        closed = true
        if Darwin.rename(staged.path, destination.path) != 0 {
            let err = POSIXErrorCode(rawValue: errno) ?? .EIO
            _ = Darwin.unlink(staged.path)
            throw POSIXError(err)
        }
    }

    public static func writeEndpoint(_ record: EndpointRecord, to file: URL = endpointFile()) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(record)
        try writeAtomic(data, to: file, permissions: 0o600)
    }

    public static func readEndpoint(from file: URL = endpointFile()) -> EndpointRecord? {
        guard let data = try? Data(contentsOf: file),
              let record = try? JSONDecoder().decode(EndpointRecord.self, from: data),
              record.isValid else {
            return nil
        }
        return record
    }
}
