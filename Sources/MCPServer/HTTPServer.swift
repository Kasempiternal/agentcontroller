import CoreJSON
import Foundation
import Network
import Security

public actor HTTPServer {
    /// Receives the request body and the caller's `X-AC-Client` id (nil when absent). The task
    /// running it is cancelled if the client hangs up before the response is written.
    public typealias Handler = @Sendable (_ body: Data, _ clientId: String?) async -> Data?

    /// Readable (not settable) so tests can hand `listenerFailed` the live listener.
    private(set) var listener: NWListener?
    private let handler: Handler
    private var port: UInt16 = 0
    private var stopped = false
    private var onPortChange: (@Sendable (UInt16, String) -> Void)?
    private var onFailure: (@Sendable () -> Void)?

    /// Shared with the `@Sendable` connection handlers, which validate the Host header against
    /// it and must see the new port after a listener restart.
    private let portBox = PortBox()

    /// Shared serial queue for NWConnection callbacks (non-blocking, avoids per-request queue allocation).
    private static let connectionQueue = DispatchQueue(label: "agentcontroller.http.conn")

    /// Per-launch bearer token. Generated in `init` (before `start()` ever runs)
    /// so there is never an auth-not-armed window. 256 bits of CSPRNG entropy,
    /// hex-encoded. Clients MUST send `Authorization: Bearer <authToken>`.
    /// Rotated whenever the listener is rebuilt (see `listenerFailed`).
    public private(set) var authToken: String

    /// Max accepted request body size (16 MiB). Larger bodies are rejected with 413.
    private static let maxBodySize = 16 * 1024 * 1024

    /// Max accepted HTTP header block size (64 KiB).
    private static let maxHeaderSize = 64 * 1024

    /// Cap on the `X-AC-Client` value so a client cannot make us hold arbitrary strings as
    /// in-flight keys.
    private static let maxClientIdLength = 128

    /// Wall-clock deadline for a complete request to arrive (slowloris protection).
    private let readDeadline: TimeInterval

    /// Wall-clock deadline for writing a response (zero-window peer protection).
    private static let writeDeadline: TimeInterval = 15

    /// Restart attempts after a listener dies, with doubling backoff from 0.5s.
    private static let restartAttempts = 6

    public var assignedPort: UInt16 { port }

    public init(readDeadline: TimeInterval = 10, handler: @escaping Handler) {
        self.handler = handler
        self.readDeadline = readDeadline
        self.authToken = Self.generateToken()
    }

    /// Called with the new port AND the new token whenever the listener had to be rebuilt
    /// after it failed. Not called for the initial `start()`.
    public func setPortChangeHandler(_ handler: @escaping @Sendable (UInt16, String) -> Void) {
        onPortChange = handler
    }

    /// Called if the listener dies permanently after exhausting all restart attempts.
    public func setFailureHandler(_ handler: @escaping @Sendable () -> Void) {
        onFailure = handler
    }

    /// 32 random bytes (256 bits) from the system CSPRNG, hex-encoded.
    private static func generateToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in 0..<bytes.count {
                bytes[i] = UInt8.random(in: UInt8.min...UInt8.max)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    public func start() async throws -> UInt16 {
        stopped = false
        return try await launchListener(preferring: nil)
    }

    private func launchListener(preferring preferred: UInt16?) async throws -> UInt16 {
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        // Pin the listener to IPv4 loopback so it never binds 0.0.0.0/::.
        let requested = preferred.flatMap(NWEndpoint.Port.init(rawValue:)) ?? .any
        params.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: requested)

        let listener = try NWListener(using: params)
        self.listener = listener

        let token = authToken
        let handler = self.handler
        let portBox = self.portBox
        let readDeadline = self.readDeadline

        do {
            let bound: UInt16 = try await withCheckedThrowingContinuation { continuation in
                let latch = OnceThrowingLatch(continuation)

                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        if let port = listener.port?.rawValue {
                            portBox.set(port)
                            latch.resume(returning: port)
                        }
                    case .failed(let error):
                        if latch.resume(throwing: error) {
                            listener.cancel()
                        } else {
                            Task { await self?.listenerFailed(listener) }
                        }
                    case .cancelled:
                        latch.resume(throwing: CancellationError())
                    default:
                        break
                    }
                }

                listener.newConnectionHandler = { connection in
                    Task {
                        await Self.handleConnection(
                            connection,
                            handler: handler,
                            authToken: token,
                            expectedPort: portBox.get(),
                            readDeadline: readDeadline
                        )
                    }
                }

                listener.start(queue: DispatchQueue(label: "agentcontroller.http"))
            }
            port = bound
            return bound
        } catch {
            listener.cancel()
            if self.listener === listener { self.listener = nil }
            throw error
        }
    }

    func listenerFailed(_ failed: NWListener) async {
        guard !stopped, listener === failed else { return }
        failed.cancel()
        listener = nil

        authToken = Self.generateToken()

        var delay: UInt64 = 500_000_000
        for _ in 0..<Self.restartAttempts {
            if stopped { return }
            do {
                let reborn: UInt16
                do { reborn = try await launchListener(preferring: port) }
                catch { reborn = try await launchListener(preferring: nil) }
                if stopped {
                    listener?.cancel()
                    listener = nil
                    return
                }
                onPortChange?(reborn, authToken)
                return
            } catch {
                try? await Task.sleep(nanoseconds: delay)
                delay = min(delay * 2, 8_000_000_000)
            }
        }
        port = 0
        portBox.set(0)
        onFailure?()
        FileHandle.standardError.write(Data("AgentController MCP listener failed and could not be restarted\n".utf8))
    }

    public func stop() {
        stopped = true
        listener?.cancel()
        listener = nil
    }

    // MARK: - Connection handling

    struct ParsedHead: Sendable, Equatable {
        let method: String
        let path: String
        let headers: [String: String]
        let contentLength: Int
        let bodyStart: Int
    }

    enum HeadError: Error, Sendable, Equatable {
        case badRequest(String)
        case payloadTooLarge
        case methodNotAllowed
        case notFound
    }

    private enum ReceiveOutcome: Sendable {
        case ok(head: ParsedHead, body: Data)
        case rejected(status: String, message: String, extraHeaders: [String: String])
        case dropped
    }

    private static func handleConnection(
        _ connection: NWConnection,
        handler: @escaping Handler,
        authToken: String,
        expectedPort: UInt16,
        readDeadline: TimeInterval
    ) async {
        connection.start(queue: connectionQueue)

        let outcome = await receiveHTTPRequest(connection, deadline: readDeadline)

        let head: ParsedHead
        let body: Data
        switch outcome {
        case .ok(let parsedHead, let parsedBody):
            head = parsedHead
            body = parsedBody
        case .rejected(let status, let message, let extra):
            await sendResponse(connection, data: buildSimpleResponse(status: status, message: message, extraHeaders: extra))
            connection.cancel()
            return
        case .dropped:
            connection.cancel()
            return
        }

        // Reject DNS-rebinding / browser-originated requests.
        if head.headers["origin"] != nil {
            await sendResponse(connection, data: buildSimpleResponse(
                status: "403 Forbidden", message: "Origin not allowed"))
            connection.cancel()
            return
        }
        if !isHostAllowed(head.headers["host"], expectedPort: expectedPort) {
            await sendResponse(connection, data: buildSimpleResponse(
                status: "403 Forbidden", message: "Host not allowed"))
            connection.cancel()
            return
        }

        // Require Authorization: Bearer <authToken>, constant-time compare.
        guard let authValue = head.headers["authorization"],
              authMatches(authValue, expected: authToken) else {
            await sendResponse(connection, data: buildSimpleResponse(
                status: "401 Unauthorized",
                message: "Missing or invalid bearer token",
                extraHeaders: ["WWW-Authenticate": "Bearer"]))
            connection.cancel()
            return
        }

        let clientId = head.headers["x-ac-client"]
            .map { String($0.prefix(maxClientIdLength)) }
            .flatMap { $0.isEmpty ? nil : $0 }

        let work = Task { await handler(body, clientId) }
        let workFinished = OnceFlag()
        cancelWhenPeerCloses(connection) {
            if !workFinished.isClaimed { work.cancel() }
        }
        let responseBody = await work.value
        _ = workFinished.claim()

        let httpResponse: Data
        if let responseBody {
            httpResponse = buildHTTPResponse(body: responseBody)
        } else {
            httpResponse = Data("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n".utf8)
        }

        await sendResponse(connection, data: httpResponse)
        connection.cancel()
    }

    private static func cancelWhenPeerCloses(_ connection: NWConnection, _ onClose: @escaping @Sendable () -> Void) {
        func listen() {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, isComplete, error in
                if error != nil || isComplete {
                    onClose()
                    return
                }
                listen()
            }
        }
        listen()
    }

    private static func receiveHTTPRequest(_ connection: NWConnection, deadline: TimeInterval) async -> ReceiveOutcome {
        let timedOut = OnceFlag()
        let received = await withTaskGroup(of: ReceiveOutcome?.self) { group -> ReceiveOutcome? in
            group.addTask {
                await receiveLoop(connection)
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: UInt64(max(0, deadline) * 1_000_000_000))
                guard !Task.isCancelled else { return nil }
                _ = timedOut.claim()
                connection.cancel()
                return nil
            }
            for await result in group {
                if let result {
                    group.cancelAll()
                    return result
                }
            }
            return nil
        }
        if timedOut.isClaimed { return .dropped }
        return received ?? .dropped
    }

    private static let continueResponse = Data("HTTP/1.1 100 Continue\r\n\r\n".utf8)

    private static func receiveLoop(_ connection: NWConnection) async -> ReceiveOutcome {
        await withCheckedContinuation { (continuation: CheckedContinuation<ReceiveOutcome, Never>) in
            let latch = OnceLatch(continuation)
            var accumulated = Data()
            var parsedHead: ParsedHead?
            var headerSearchFrom = 0

            func finish(_ outcome: ReceiveOutcome) {
                latch.resume(outcome)
            }

            func receive() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { content, _, isComplete, error in
                    if let data = content {
                        accumulated.append(data)
                    }

                    // Parse headers exactly once when `\r\n\r\n` first arrives.
                    if parsedHead == nil {
                        if let headerEnd = findHeaderEnd(in: accumulated, from: headerSearchFrom) {
                            switch parseHead(accumulated, bodyStart: headerEnd) {
                            case .success(let head):
                                parsedHead = head
                                // Answer `Expect: 100-continue` only after headers and size passed validation.
                                if head.headers["expect"]?.lowercased() == "100-continue",
                                   accumulated.count < head.bodyStart + head.contentLength {
                                    connection.send(content: continueResponse, completion: .idempotent)
                                }
                            case .failure(let headError):
                                finish(Self.outcome(for: headError))
                                return
                            }
                        } else {
                            if accumulated.count > maxHeaderSize {
                                finish(.rejected(status: "431 Request Header Fields Too Large",
                                                 message: "Request headers exceed limit", extraHeaders: [:]))
                                return
                            }
                            headerSearchFrom = max(0, accumulated.count - 3)
                        }
                    }

                    if let head = parsedHead {
                        let totalNeeded = head.bodyStart + head.contentLength
                        if accumulated.count >= totalNeeded {
                            let body = Data(accumulated[head.bodyStart..<totalNeeded])
                            finish(.ok(head: head, body: body))
                            return
                        }
                        if accumulated.count > maxBodySize + maxHeaderSize {
                            finish(.rejected(status: "413 Payload Too Large",
                                             message: "Request body exceeds limit", extraHeaders: [:]))
                            return
                        }
                    }

                    if error != nil || isComplete {
                        if accumulated.isEmpty {
                            finish(.dropped)
                        } else if parsedHead != nil {
                            // Premature EOF before declared Content-Length arrived: never pass truncated JSON.
                            finish(.rejected(status: "400 Bad Request",
                                             message: "Incomplete request body", extraHeaders: [:]))
                        } else {
                            finish(.dropped)
                        }
                        return
                    }
                    receive()
                }
            }
            receive()
        }
    }

    private static func outcome(for headError: HeadError) -> ReceiveOutcome {
        switch headError {
        case .badRequest(let msg):
            return .rejected(status: "400 Bad Request", message: msg, extraHeaders: [:])
        case .payloadTooLarge:
            return .rejected(status: "413 Payload Too Large", message: "Request body exceeds limit", extraHeaders: [:])
        case .methodNotAllowed:
            return .rejected(status: "405 Method Not Allowed", message: "Only POST is allowed", extraHeaders: ["Allow": "POST"])
        case .notFound:
            return .rejected(status: "404 Not Found", message: "Endpoint is POST /mcp", extraHeaders: [:])
        }
    }

    private static let headerTerminator = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    static func findHeaderEnd(in data: Data, from offset: Int = 0) -> Int? {
        let start = min(max(0, offset), data.count)
        guard start < data.count else { return nil }
        return data.range(of: headerTerminator, in: start..<data.count)?.upperBound
    }

    /// Strict HTTP/1.x head parser: validates UTF-8, request line (`POST /mcp HTTP/1.x`),
    /// rejects `Transfer-Encoding`, rejects duplicate/non-integer/negative/over-limit `Content-Length`.
    static func parseHead(_ data: Data, bodyStart: Int) -> Result<ParsedHead, HeadError> {
        let headerBytes = data.prefix(bodyStart)
        guard let headerStr = String(bytes: headerBytes, encoding: .utf8) else {
            return .failure(.badRequest("Malformed non-UTF-8 HTTP headers"))
        }

        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .failure(.badRequest("Missing HTTP request line"))
        }

        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else {
            return .failure(.badRequest("Malformed HTTP request line"))
        }
        let method = String(parts[0])
        let target = String(parts[1])

        guard method == "POST" else {
            return .failure(.methodNotAllowed)
        }
        guard target == "/mcp" else {
            return .failure(.notFound)
        }

        var headers: [String: String] = [:]
        var contentLength: Int?

        for line in lines.dropFirst() {
            if line.isEmpty { break }
            guard let colon = line.firstIndex(of: ":") else {
                return .failure(.badRequest("Malformed HTTP header line"))
            }
            let key = line[line.startIndex..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                return .failure(.badRequest("Empty HTTP header name"))
            }

            if key == "transfer-encoding" {
                return .failure(.badRequest("Transfer-Encoding is not supported"))
            }
            if key == "content-length" {
                if contentLength != nil {
                    return .failure(.badRequest("Duplicate Content-Length header"))
                }
                guard !value.isEmpty,
                      value.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }),
                      let parsed = Int(value) else {
                    return .failure(.badRequest("Invalid Content-Length header"))
                }
                if parsed > maxBodySize {
                    return .failure(.payloadTooLarge)
                }
                contentLength = parsed
            }
            headers[key] = value
        }

        return .success(ParsedHead(
            method: method,
            path: target,
            headers: headers,
            contentLength: contentLength ?? 0,
            bodyStart: bodyStart
        ))
    }

    /// Allow only loopback Host values for this server's port (DNS-rebinding defense).
    private static func isHostAllowed(_ host: String?, expectedPort: UInt16) -> Bool {
        guard let host else { return false }
        let allowed: Set<String> = [
            "127.0.0.1:\(expectedPort)",
            "localhost:\(expectedPort)",
        ]
        return allowed.contains(host.lowercased())
    }

    private static func authMatches(_ headerValue: String, expected: String) -> Bool {
        let trimmed = headerValue.trimmingCharacters(in: .whitespaces)
        let prefix = "bearer "
        guard trimmed.lowercased().hasPrefix(prefix) else { return false }
        let presented = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
        return constantTimeEquals(Array(presented.utf8), Array(expected.utf8))
    }

    private static func constantTimeEquals(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        var diff: UInt8 = a.count == b.count ? 0 : 1
        let count = max(a.count, b.count)
        guard count > 0 else { return diff == 0 }
        for i in 0..<count {
            let x = i < a.count ? a[i] : 0
            let y = i < b.count ? b[i] : 0
            diff |= (x ^ y)
        }
        return diff == 0
    }

    private static func buildHTTPResponse(body: Data) -> Data {
        let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        return response
    }

    /// Generic non-2xx response builder (400/401/403/404/405/413/431) with properly JSON-encoded error body.
    static func buildSimpleResponse(
        status: String,
        message: String,
        extraHeaders: [String: String] = [:]
    ) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message]))
            ?? Data(#"{"error":"Request failed"}"#.utf8)
        var header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\n"
        for (k, v) in extraHeaders {
            header += "\(k): \(v)\r\n"
        }
        header += "Connection: close\r\n\r\n"
        var response = Data(header.utf8)
        response.append(body)
        return response
    }

    private static func sendResponse(_ connection: NWConnection, data: Data) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let latch = OnceLatch(continuation)
            let timeoutTask = Task {
                try? await Task.sleep(for: .seconds(writeDeadline))
                guard !Task.isCancelled else { return }
                if latch.resume(()) {
                    connection.cancel()
                }
            }
            connection.send(content: data, completion: .contentProcessed { _ in
                timeoutTask.cancel()
                latch.resume(())
            })
        }
    }
}

/// Lock-backed mutable port holder shared with `@Sendable` connection handlers.
private final class PortBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: UInt16 = 0

    func set(_ p: UInt16) {
        lock.lock(); defer { lock.unlock() }
        value = p
    }

    func get() -> UInt16 {
        lock.lock(); defer { lock.unlock() }
        return value
    }
}
