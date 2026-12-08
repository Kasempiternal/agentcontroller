import CoreJSON
import Foundation

/// `agentcontroller mcp`: the sole stdio MCP transport, relaying newline-delimited
/// JSON-RPC to the running app's loopback endpoint.
public final class MCPBridge: @unchecked Sendable {
    public static let maxInFlight = 8
    public static let requestDeadline: TimeInterval = 180
    /// How long a request that found the app dead waits for its relaunch to publish an endpoint.
    static let relaunchWait: TimeInterval = 25

    private let session: URLSession
    private let cache: EndpointCache
    private let listener: ListenerCheck
    private let launcher: AppLaunching
    private let dispatcher = BoundedDispatcher(limit: MCPBridge.maxInFlight)
    private let output: LineOutput
    private let inFlight = DispatchGroup()
    private let work = DispatchQueue(label: "agentcontroller.mcp.work", attributes: .concurrent)
    private var signalSources: [DispatchSourceSignal] = []

    private let relaunchWait: TimeInterval
    private let clientID = "cli-\(getpid())-\(UUID().uuidString.lowercased().prefix(8))"

    public convenience init() {
        let launcher = ThrottledLauncher(OpenLauncher())
        self.init(cache: EndpointCache(onMissing: { launcher.launch() }),
                  output: StdoutWriter(), launcher: launcher, relaunchWait: MCPBridge.relaunchWait)
    }

    init(cache: EndpointCache, output: LineOutput, listener: ListenerCheck = ListenerCheck(),
         launcher: AppLaunching = NoLauncher(), relaunchWait: TimeInterval = 0) {
        self.cache = cache
        self.output = output
        self.listener = listener
        self.launcher = launcher
        self.relaunchWait = relaunchWait
        self.session = LoopbackClient.makeSession(
            maxConnectionsPerHost: Self.maxInFlight * 2,
            timeout: Self.requestDeadline
        )
    }

    public func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        signalSources = [SIGTERM, SIGINT].map { number -> DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { [self] in shutDown() }
            source.resume()
            return source
        }
        readStdin()
        inFlight.wait()
        output.flush(timeout: 2.0)
        exit(0)
    }

    func waitUntilIdle(timeout: TimeInterval) -> Bool {
        inFlight.wait(timeout: .now() + timeout) == .success
    }

    private func shutDown() -> Never {
        session.invalidateAndCancel()
        output.cancelAndFlush(timeout: 0.5)
        exit(0)
    }

    private func readStdin() {
        var framer = LineFramer()
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(STDIN_FILENO, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                break
            }
            if count == 0 { break }
            for line in framer.push(Data(buffer[0..<count])) { accept(line) }
        }
        if let tail = framer.finish() { accept(tail) }
    }

    func accept(_ line: Data) {
        inFlight.enter()
        dispatcher.submit(gated: MCPLine.mayBeToolCall(line)) { [self] done in
            work.async { [self] in
                forward(line) {
                    done()
                    self.inFlight.leave()
                }
            }
        }
    }

    private func forward(_ line: Data, completion: @escaping () -> Void) {
        let endpoint: Endpoint
        do {
            endpoint = try cache.resolve()
        } catch is EndpointCache.StartupTimedOut {
            // Startup wait already launched the app and waited the full startup window;
            // do not stack a second relaunch wait on top of it.
            fail(line, Self.notRunningMessage)
            completion()
            return
        } catch {
            relaunchAndResend(line, completion: completion)
            return
        }
        send(line, to: endpoint, retried: false, recovered: false, completion: completion)
    }

    private func send(_ line: Data, to endpoint: Endpoint, retried: Bool, recovered: Bool, completion: @escaping () -> Void) {
        guard listener.isOurs(endpoint) else {
            if !retried, let fresh = cache.refresh(replacing: endpoint) {
                send(line, to: fresh, retried: true, recovered: recovered, completion: completion)
                return
            }
            if !recovered {
                relaunchAndResend(line, completion: completion)
                return
            }
            fail(line, Self.notRunningMessage)
            completion()
            return
        }

        let request = LoopbackClient.makeRequest(
            endpoint: endpoint,
            body: line,
            clientID: clientID,
            timeout: Self.requestDeadline
        )

        session.dataTask(with: request) { [self] data, response, error in
            if let error {
                let code = (error as? URLError)?.code
                switch code {
                case .cannotConnectToHost, .cannotFindHost:
                    if !retried, let fresh = cache.refresh(replacing: endpoint) {
                        send(line, to: fresh, retried: true, recovered: recovered, completion: completion)
                        return
                    }
                    if !recovered {
                        relaunchAndResend(line, completion: completion)
                        return
                    }
                    fail(line, Self.notRunningMessage)
                case .timedOut:
                    fail(line, "AgentController did not respond within \(Int(Self.requestDeadline))s (server busy or hung on the target app).")
                case .cancelled:
                    break
                default:
                    fail(line, "AgentController connection failed: \(error.localizedDescription)")
                }
                completion()
                return
            }

            guard listener.peerIsOurs(endpoint.port) else {
                fail(line, "Refused response from 127.0.0.1:\(endpoint.port): connected peer does not belong to this user.")
                completion()
                return
            }

            guard let http = response as? HTTPURLResponse else {
                fail(line, "AgentController returned a response the bridge could not read.")
                completion()
                return
            }

            switch http.statusCode {
            case 200:
                if let data, !data.isEmpty { output.writeLine(data) }
            case 204:
                break
            case 401:
                if !retried, let fresh = cache.refresh(replacing: endpoint) {
                    send(line, to: fresh, retried: true, recovered: recovered, completion: completion)
                    return
                }
                fail(line, "AgentController rejected the auth token (HTTP 401). Run `open -g -j /Applications/AgentController.app` after quitting it once to reissue one, or retry.")
            default:
                fail(line, "AgentController rejected the request (HTTP \(http.statusCode)).")
            }
            completion()
        }.resume()
    }

    private func relaunchAndResend(_ line: Data, completion: @escaping () -> Void) {
        work.async { [self] in
            launcher.launch()
            if let fresh = cache.awaitEndpoint(timeout: relaunchWait, accept: { [listener] in listener.isOurs($0) }) {
                send(line, to: fresh, retried: true, recovered: true, completion: completion)
            } else {
                fail(line, Self.notRunningMessage)
                completion()
            }
        }
    }

    static let notRunningMessage = "AgentController is not running and the bridge could not start it. "
        + "Run `open -g -j /Applications/AgentController.app` yourself (background, no focus change), "
        + "wait a few seconds and retry. Do not ask the user to launch it; if the app is not installed, "
        + "build it with ./build.sh in the agentcontroller repo."

    private func fail(_ line: Data, _ message: String) {
        FileHandle.standardError.write(Data("agentcontroller mcp: \(message)\n".utf8))
        guard let id = MCPLine.envelope(of: line).id else { return }
        output.writeLine(MCPLine.errorLine(id: id, code: -32000, message: message))
    }
}

protocol LineOutput: AnyObject, Sendable {
    func writeLine(_ body: Data)
    func flush(timeout: TimeInterval)
    func cancelAndFlush(timeout: TimeInterval)
}

extension LineOutput {
    func flush() { flush(timeout: 2.0) }
    func flush(timeout: TimeInterval) {}
    func cancelAndFlush(timeout: TimeInterval) { flush(timeout: timeout) }
}

/// Serialized writer to stdout so large multi-megabyte replies never interleave mid-line.
final class StdoutWriter: LineOutput, @unchecked Sendable {
    private let queue = DispatchQueue(label: "agentcontroller.mcp.stdout")
    private let shuttingDown = OnceFlag()

    func writeLine(_ body: Data) {
        queue.async { [self] in
            if shuttingDown.isClaimed { return }
            let line = MCPLine.singleLine(body)
            guard writeAll(line), writeAll(Data([0x0A])) else {
                exit(0)
            }
        }
    }

    /// Waits up to `timeout` seconds for queued lines to finish without deadlocking on a wedged pipe.
    func flush(timeout: TimeInterval = 2.0) {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + max(0, timeout))
    }

    /// Marks shutdown so any EAGAIN retry loop exits promptly instead of hanging signal termination.
    func cancelAndFlush(timeout: TimeInterval = 0.5) {
        _ = shuttingDown.claim()
        flush(timeout: timeout)
    }

    private func writeAll(_ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var offset = 0
            while offset < raw.count {
                if shuttingDown.isClaimed { return false }
                let written = write(STDOUT_FILENO, base + offset, raw.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN {
                        usleep(1_000)
                        continue
                    }
                    return false
                }
                offset += written
            }
            return true
        }
    }
}
