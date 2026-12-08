import Foundation
import os

/// Lock-backed single-shot boolean flag for `@Sendable` callbacks and race guards.
public final class OnceFlag: Sendable {
    private let state = OSAllocatedUnfairLock<Bool>(initialState: false)

    public init() {}

    /// Returns true exactly once (for the first caller), false for all subsequent calls.
    public func claim() -> Bool {
        state.withLock { claimed in
            if claimed { return false }
            claimed = true
            return true
        }
    }

    public var isClaimed: Bool {
        state.withLock { $0 }
    }
}

/// Lock-backed single-shot non-throwing continuation latch.
/// Guarantees `resume(returning:)` runs at most once even under concurrent races.
public final class OnceLatch<Value: Sendable>: Sendable {
    private let state: OSAllocatedUnfairLock<CheckedContinuation<Value, Never>?>

    public init(_ continuation: CheckedContinuation<Value, Never>) {
        self.state = OSAllocatedUnfairLock(initialState: continuation)
    }

    @discardableResult
    public func resume(_ value: Value) -> Bool {
        let pending = state.withLock { continuation -> CheckedContinuation<Value, Never>? in
            let current = continuation
            continuation = nil
            return current
        }
        guard let pending else { return false }
        pending.resume(returning: value)
        return true
    }
}

/// Lock-backed single-shot throwing continuation latch.
/// Guarantees `resume` runs at most once even under concurrent state callbacks.
public final class OnceThrowingLatch<Value: Sendable>: Sendable {
    private let state: OSAllocatedUnfairLock<CheckedContinuation<Value, Error>?>

    public init(_ continuation: CheckedContinuation<Value, Error>) {
        self.state = OSAllocatedUnfairLock(initialState: continuation)
    }

    @discardableResult
    public func resume(returning value: Value) -> Bool {
        let pending = state.withLock { continuation -> CheckedContinuation<Value, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        guard let pending else { return false }
        pending.resume(returning: value)
        return true
    }

    @discardableResult
    public func resume(throwing error: Error) -> Bool {
        let pending = state.withLock { continuation -> CheckedContinuation<Value, Error>? in
            let current = continuation
            continuation = nil
            return current
        }
        guard let pending else { return false }
        pending.resume(throwing: error)
        return true
    }
}

/// One-shot signal supporting a bounded async wait with clean timeout cancellation.
/// Once signaled, any pending timeout task is cancelled immediately so neither
/// `self` nor the timer lingers after early completion.
public final class OnceSignal: Sendable {
    private struct State: Sendable {
        var signaled = false
        var waiter: CheckedContinuation<Bool, Never>?
        var timeoutTask: Task<Void, Never>?
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())

    public init() {}

    public func signal() {
        let (pending, timer) = state.withLock { current -> (CheckedContinuation<Bool, Never>?, Task<Void, Never>?) in
            current.signaled = true
            let waiter = current.waiter
            current.waiter = nil
            let task = current.timeoutTask
            current.timeoutTask = nil
            return (waiter, task)
        }
        timer?.cancel()
        pending?.resume(returning: true)
    }

    /// Returns true if signaled before `timeout` elapsed, false on timeout.
    public func wait(timeout: TimeInterval) async -> Bool {
        await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
            let alreadySignaled = state.withLock { current -> Bool in
                if current.signaled {
                    return true
                }
                current.waiter = continuation
                let delay = max(0, timeout)
                current.timeoutTask = Task.detached { [weak self] in
                    try? await Task.sleep(for: .seconds(delay))
                    guard !Task.isCancelled, let self else { return }
                    let pending = self.state.withLock { s -> CheckedContinuation<Bool, Never>? in
                        let w = s.waiter
                        s.waiter = nil
                        s.timeoutTask = nil
                        return w
                    }
                    pending?.resume(returning: false)
                }
                return false
            }
            if alreadySignaled {
                continuation.resume(returning: true)
            }
        }
    }
}
