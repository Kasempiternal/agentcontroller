import Foundation
import AccessibilityEngine

/// Element handles issued by non-AX backends (WebKit, CDP, Blender, iOS Simulator).
/// All handles share `ElementHandleStore`'s monotonic `eN` sequence so ids never collide.
public enum RoutedRef: Sendable, Equatable {
    /// `document` is the main frame's loaderId when the node was read.
    case cdp(sessionKey: String, document: String, backendNodeId: Int, role: String, label: String)
    /// Carries the exact Blender endpoint the snapshot was taken from.
    case blender(name: String, kind: String, endpoint: BlenderEndpoint)
    case ios(udid: String, identifier: String, role: String, label: String, x: Double, y: Double, width: Double, height: Double)
    /// `document` is "<navigation epoch>.<snapshot generation>".
    case webkit(page: String, document: String, index: Int, role: String, label: String)

    public var backend: CapabilityRecord.Backend {
        switch self {
        case .cdp: return .cdp
        case .blender(_, _, let endpoint): return endpoint.kind
        case .ios: return .iosSim
        case .webkit: return .webkit
        }
    }

    public var scope: RoutedScope {
        switch self {
        case .cdp(let key, _, _, _, _): return .cdp(key)
        case .blender(_, _, let endpoint): return .blender(endpoint.address)
        case .ios(let udid, _, _, _, _, _, _, _): return .ios(udid)
        case .webkit(let key, _, _, _, _): return .webkit(key)
        }
    }
}

/// Ownership scope for routed handles. Re-snapshotting or closing a scope retires its ids.
public enum RoutedScope: Sendable, Hashable {
    case cdp(String)
    case blender(String)
    case ios(String)
    case webkit(String)
}

/// Unified handle registry across AX (`ElementHandleStore`) and routed backends (WebKit, CDP,
/// Blender, iOS Simulator). Tracks AX handle -> PID mapping for `elementId`-without-`app`
/// auto-resolution and enforces scope eviction when a WebKit page or CDP session closes.
public actor HandleRegistry {
    public static let shared = HandleRegistry()

    private var routedHandles: [String: (ref: RoutedRef, scope: RoutedScope)] = [:]
    private var retiredRoutedIDs: Set<String> = []

    // MARK: - Routed handles

    /// Replace every handle belonging to `scope` with `refs`, allocating fresh monotonic ids.
    public func replace(refs: [RoutedRef], scope: RoutedScope) async -> [String] {
        let ids = refs.isEmpty ? [] : await ElementHandleStore.shared.allocateIDs(count: refs.count)
        evict(scope: scope)
        for (id, ref) in zip(ids, refs) {
            routedHandles[id] = (ref, scope)
            retiredRoutedIDs.remove(id)
        }
        return ids
    }

    /// Evict every handle owned by `scope` (called when a WebKit page closes or CDP forgets a session).
    public func evict(scope: RoutedScope) {
        let stale = routedHandles.filter { $0.value.scope == scope }.map(\.key)
        for id in stale {
            routedHandles.removeValue(forKey: id)
            retiredRoutedIDs.insert(id)
        }
        if retiredRoutedIDs.count > 4096 {
            retiredRoutedIDs.removeAll(keepingCapacity: true)
        }
    }

    public func resolve(_ id: String) -> RoutedRef? {
        routedHandles[id]?.ref
    }

    /// True when `id` was issued for a routed backend and has since been retired/evicted.
    public func isRetiredRouted(_ id: String) -> Bool {
        retiredRoutedIDs.contains(id)
    }

    // MARK: - AX handles

    /// Register AX elements via `ElementHandleStore`.
    @discardableResult
    public func replaceAX(
        with elements: [AXElement],
        fingerprints: [AXElementFingerprint?] = [],
        pid: pid_t
    ) async -> [String] {
        await ElementHandleStore.shared.replace(with: elements, fingerprints: fingerprints, pid: pid)
    }

    /// Resolve the owning PID of a live AX handle (for calls that omit `app`/`pid`).
    public func axPID(for id: String) async -> pid_t? {
        await ElementHandleStore.shared.pid(for: id)
    }

    /// Look up an AX handle in `ElementHandleStore`, enforcing `expectedPID`.
    public func lookupAX(_ id: String, expectedPID: pid_t) async -> ElementHandleStore.Resolution {
        await ElementHandleStore.shared.lookup(id, expectedPID: expectedPID)
    }

    public func noteActedAX(_ id: String) async {
        await ElementHandleStore.shared.noteActed(id)
    }

    public func resetForTests() {
        routedHandles.removeAll()
        retiredRoutedIDs.removeAll()
    }
}
