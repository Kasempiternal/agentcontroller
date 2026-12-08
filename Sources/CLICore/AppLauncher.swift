import CoreJSON
import Foundation
import PortOwnership

/// Starts the menu-bar app when a client needs it and it is not running.
public protocol AppLaunching: Sendable {
    /// Starts the app and returns at once. Must never bring it to the front.
    func launch()
}

/// What tests inject: starting a real app from a unit test would be a side effect.
public struct NoLauncher: AppLaunching {
    public init() {}
    public func launch() {}
}

/// `open -g -j`: `-g` keeps the launch from taking the foreground and `-j` starts it hidden.
public struct OpenLauncher: AppLaunching, @unchecked Sendable {
    public static let bundleID = AgentControllerPaths.bundleID
    public static var installedPaths: [String] { AgentControllerPaths.installedAppPaths() }
    public static let executableSuffix = AgentControllerPaths.executableSuffix
    public static let devExecutableSuffix = "/AgentController"

    private let isRunning: () -> Bool
    private let run: ([String]) -> Void
    private let lockPath: String

    public static var defaultLockPath: String { AgentControllerPaths.launchLockPath() }
    static let lockLifetime: TimeInterval = 20

    public init(isRunning: @escaping () -> Bool = OpenLauncher.defaultIsRunning,
                run: @escaping ([String]) -> Void = OpenLauncher.runOpen,
                lockPath: String = OpenLauncher.defaultLockPath) {
        self.isRunning = isRunning
        self.run = run
        self.lockPath = lockPath
    }

    /// Detects both bundled `.app` copies and `swift run` dev builds (`.../.build/.../AgentController`).
    public static func defaultIsRunning() -> Bool {
        if LoopbackListener.userProcessRuns(executablePathSuffix: executableSuffix) {
            return true
        }
        return LoopbackListener.userProcessRuns(executablePathSuffix: devExecutableSuffix)
    }

    /// `mkdir` is atomic across processes: exactly one caller creates the directory.
    func acquireLock(now: Date = Date()) -> Bool {
        if mkdir(lockPath, 0o700) == 0 { return true }
        guard errno == EEXIST,
              let attributes = try? FileManager.default.attributesOfItem(atPath: lockPath),
              let created = attributes[.modificationDate] as? Date,
              now.timeIntervalSince(created) >= Self.lockLifetime else { return false }
        rmdir(lockPath)
        return mkdir(lockPath, 0o700) == 0
    }

    static func arguments(fileExists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> [String] {
        if let path = installedPaths.first(where: fileExists) { return ["-g", "-j", path] }
        return ["-g", "-j", "-b", bundleID]
    }

    public func launch() {
        guard !isRunning(), acquireLock() else { return }
        run(Self.arguments())
    }

    public static func runOpen(_ arguments: [String]) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            FileHandle.standardError.write(Data("agentcontroller: failed to launch app: \(error.localizedDescription)\n".utf8))
        }
    }
}

/// Lets a burst of failing requests start the app once per window, not once each.
public final class ThrottledLauncher: AppLaunching, @unchecked Sendable {
    private let base: AppLaunching
    private let interval: TimeInterval
    private let now: () -> Date
    private let lock = NSLock()
    private var last: Date?

    public init(_ base: AppLaunching, interval: TimeInterval = 20, now: @escaping () -> Date = Date.init) {
        self.base = base
        self.interval = interval
        self.now = now
    }

    public func launch() {
        lock.lock()
        let due = last.map { now().timeIntervalSince($0) >= interval } ?? true
        if due { last = now() }
        lock.unlock()
        if due { base.launch() }
    }
}
