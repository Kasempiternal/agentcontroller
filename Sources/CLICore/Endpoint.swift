import CoreJSON
import Foundation
import PortOwnership

/// Talks to the AgentController menu-bar app over the same loopback JSON-RPC endpoint the
/// MCP bridge uses. The CLI is deliberately a client of the running app so one process owns
/// Accessibility, Screen Recording, and Focus Guard.
public struct Endpoint: Equatable, Sendable {
    public let port: UInt16
    public let token: String
    public let pid: pid_t

    public init(port: UInt16, token: String, pid: pid_t = 0) {
        self.port = port
        self.token = token
        self.pid = pid
    }

    /// Always 127.0.0.1: the port is a UInt16 by construction, so file contents can only
    /// ever choose a loopback port, never a host.
    public var url: URL {
        var components = URLComponents()
        components.scheme = "http"
        components.host = "127.0.0.1"
        components.port = Int(port)
        components.path = "/mcp"
        return components.url ?? URL(fileURLWithPath: "/")
    }

    public static var endpointFile: String {
        AgentControllerPaths.endpointFile().path
    }

    public enum Failure: Error, CustomStringConvertible {
        case notRunning
        case unreachable(String)
        case rejected(Int)
        case badResponse
        case rpc(String)

        public var description: String {
            switch self {
            case .notRunning:
                return """
                AgentController is not running.

                Start the menu-bar app in the background (no focus change):
                    open -g -j -a AgentController

                If it is not installed, build it from a checkout with ./build.sh
                """
            case .unreachable(let detail):
                return "Cannot reach AgentController on localhost: \(detail)\nThe app may have just restarted. Try again."
            case .rejected(let code):
                return code == 401
                    ? "AgentController rejected the auth token (HTTP 401). Restart the app to reissue one."
                    : "AgentController rejected the request (HTTP \(code))."
            case .badResponse:
                return "AgentController returned a response this CLI could not parse."
            case .rpc(let message):
                return message
            }
        }
    }

    /// Reads the atomic JSON endpoint record (`~/.agentcontroller/mcp-endpoint.json`).
    public static func discover(endpointFile: String = Endpoint.endpointFile) throws -> Endpoint {
        guard let record = AgentControllerPaths.readEndpoint(from: URL(fileURLWithPath: endpointFile)) else {
            throw Failure.notRunning
        }
        return Endpoint(port: record.port, token: record.token, pid: record.pid)
    }

    /// One JSON-RPC round trip. Synchronous on purpose: a CLI process runs one command and exits.
    public func call(
        method: String,
        params: [String: Any]?,
        listenerIsOurs: (UInt16) -> Bool = { LoopbackListener.owner(port: $0) != nil },
        peerVerified: @escaping @Sendable (UInt16) -> Bool = { LoopbackListener.allConnectedPeersBelongToCurrentUserOrClosed(port: $0) }
    ) throws -> [String: Any] {
        var body: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": method]
        if let params { body["params"] = params }

        guard listenerIsOurs(port) else {
            throw Failure.unreachable("nothing running as you is listening on 127.0.0.1:\(port), so the request and its token were not sent")
        }

        let bodyData = try JSONSerialization.data(withJSONObject: body)
        let request = LoopbackClient.makeRequest(endpoint: self, body: bodyData, timeout: 180)

        var result: Result<(Data, HTTPURLResponse), Error>?
        let done = DispatchSemaphore(value: 0)
        let targetPort = self.port
        LoopbackClient.sharedSession.dataTask(with: request) { data, response, error in
            if let error {
                result = .failure(Failure.unreachable(error.localizedDescription))
            } else if !peerVerified(targetPort) {
                result = .failure(Failure.unreachable("connected peer on 127.0.0.1:\(targetPort) does not belong to the current user"))
            } else if let data, let http = response as? HTTPURLResponse {
                result = .success((data, http))
            } else {
                result = .failure(Failure.badResponse)
            }
            done.signal()
        }.resume()
        done.wait()

        guard let result else { throw Failure.badResponse }
        let (data, http) = try result.get()
        guard http.statusCode == 200 else { throw Failure.rejected(http.statusCode) }
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw Failure.badResponse
        }
        if let error = object["error"] as? [String: Any] {
            throw Failure.rpc(error["message"] as? String ?? "unknown JSON-RPC error")
        }
        guard let payload = object["result"] as? [String: Any] else { throw Failure.badResponse }
        return payload
    }

    /// Every registered tool, as `tools/list` returns it.
    public func tools() throws -> [[String: Any]] {
        let result = try call(method: "tools/list", params: nil)
        return result["tools"] as? [[String: Any]] ?? []
    }
}
