import Foundation
import PortOwnership

/// Checks whether the process on a loopback port is one of this user's, caching the pid per port
/// so per-request checks avoid walking all user processes.
final class ListenerCheck: @unchecked Sendable {
    private let lock = NSLock()
    private var seen: [UInt16: pid_t] = [:]
    private let owner: (UInt16) -> pid_t?
    private let holds: (pid_t, UInt16) -> Bool
    private let verifyPeer: (UInt16) -> Bool

    init(owner: @escaping (UInt16) -> pid_t? = LoopbackListener.owner(port:),
         holds: @escaping (pid_t, UInt16) -> Bool = LoopbackListener.isListening(pid:port:),
         verifyPeer: @escaping (UInt16) -> Bool = LoopbackListener.allConnectedPeersBelongToCurrentUserOrClosed(port:)) {
        self.owner = owner
        self.holds = holds
        self.verifyPeer = verifyPeer
    }

    func isOurs(_ port: UInt16) -> Bool {
        lock.lock()
        let known = seen[port]
        lock.unlock()
        if let known, holds(known, port) { return true }
        let found = owner(port)
        lock.lock()
        seen[port] = found
        lock.unlock()
        return found != nil
    }

    func isOurs(_ endpoint: Endpoint) -> Bool {
        if endpoint.pid > 0, holds(endpoint.pid, endpoint.port) {
            lock.lock()
            seen[endpoint.port] = endpoint.pid
            lock.unlock()
            return true
        }
        return isOurs(endpoint.port)
    }

    func peerIsOurs(_ port: UInt16) -> Bool {
        verifyPeer(port)
    }
}
