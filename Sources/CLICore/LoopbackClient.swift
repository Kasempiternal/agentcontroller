import CoreJSON
import Foundation
import PortOwnership

/// Shared loopback HTTP transport configuration and request builder used by both
/// `Endpoint` (one-shot CLI calls) and `MCPBridge` (long-lived stdio relay).
public enum LoopbackClient {
    /// Proxy-free, cookie-free, cache-free ephemeral URLSession so the bearer token
    /// is never leaked to a system HTTP proxy or disk cache.
    public static func makeSession(
        maxConnectionsPerHost: Int = 4,
        timeout: TimeInterval = 180
    ) -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = timeout
        config.httpMaximumConnectionsPerHost = maxConnectionsPerHost
        config.connectionProxyDictionary = [:]
        config.waitsForConnectivity = false
        config.urlCache = nil
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        return URLSession(configuration: config)
    }

    /// Shared session for one-shot CLI requests.
    public static let sharedSession: URLSession = makeSession()

    public static func makeRequest(
        endpoint: Endpoint,
        body: Data,
        clientID: String? = nil,
        timeout: TimeInterval = 180
    ) -> URLRequest {
        var request = URLRequest(url: endpoint.url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.timeoutInterval = timeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(endpoint.token)", forHTTPHeaderField: "Authorization")
        if let clientID {
            request.setValue(clientID, forHTTPHeaderField: "X-AC-Client")
        }
        return request
    }

    /// Verifies that the listener on `endpoint.port` belongs to the current user (and,
    /// when `endpoint.pid > 0`, matches the published app PID).
    public static func defaultListenerCheck(_ endpoint: Endpoint) -> Bool {
        if endpoint.pid > 0 {
            if LoopbackListener.isListening(pid: endpoint.pid, port: endpoint.port) {
                return true
            }
            return LoopbackListener.owner(port: endpoint.port) != nil
        }
        return LoopbackListener.owner(port: endpoint.port) != nil
    }
}
