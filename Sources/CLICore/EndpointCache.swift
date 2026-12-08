import Foundation

/// The app's port and token, read once from `mcp-endpoint.json` and re-read only when they stop working.
public final class EndpointCache: @unchecked Sendable {
    /// Signals that `resolve()` already waited through the initial startup launch window
    /// so the bridge does not immediately stack a second `relaunchWait` on top of it.
    public struct StartupTimedOut: Error {}

    private let lock = NSLock()
    private var current: Endpoint?
    private let discover: () throws -> Endpoint
    private let startupWait: TimeInterval
    private let startupDeadline: Date
    private let pollInterval: TimeInterval
    private let onMissing: (() -> Void)?
    private var missingReported = false

    public init(startupWait: TimeInterval = 30,
                pollInterval: TimeInterval = 0.1,
                onMissing: (() -> Void)? = nil,
                discover: @escaping () throws -> Endpoint = { try Endpoint.discover() }) {
        self.startupWait = startupWait
        self.startupDeadline = Date().addingTimeInterval(startupWait)
        self.pollInterval = pollInterval
        self.onMissing = onMissing
        self.discover = discover
    }

    /// The cached endpoint, or the file's contents. Blocks (polling) until the startup window
    /// closes, then throws if the app has still not published an endpoint.
    public func resolve() throws -> Endpoint {
        var waited = false
        while true {
            lock.lock()
            if let current { lock.unlock(); return current }
            lock.unlock()

            do {
                let found = try discover()
                lock.lock()
                current = found
                lock.unlock()
                return found
            } catch {
                let firedNow = reportMissingOnce()
                if Date() < startupDeadline {
                    waited = true
                    Thread.sleep(forTimeInterval: pollInterval)
                    continue
                }
                if (waited || (firedNow && startupWait > 0)) {
                    throw StartupTimedOut()
                }
                throw error
            }
        }
    }

    /// Called when `bad` just failed. Re-reads the endpoint file and returns the new endpoint
    /// to retry with, or nil when unchanged.
    public func refresh(replacing bad: Endpoint) -> Endpoint? {
        let fresh = try? discover()
        lock.lock()
        defer { lock.unlock() }
        if let fresh, fresh != bad {
            current = fresh
            return fresh
        }
        if current == bad { current = nil }
        return nil
    }

    /// Polls the endpoint file until it names a listener `accept` approves, or `timeout` passes.
    public func awaitEndpoint(timeout: TimeInterval, accept: (Endpoint) -> Bool) -> Endpoint? {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            if let found = try? discover(), accept(found) {
                lock.lock()
                current = found
                lock.unlock()
                return found
            }
            Thread.sleep(forTimeInterval: pollInterval)
        } while Date() < deadline
        return nil
    }

    @discardableResult
    private func reportMissingOnce() -> Bool {
        lock.lock()
        let first = !missingReported
        missingReported = true
        lock.unlock()
        if first { onMissing?() }
        return first
    }
}
