import AccessibilityEngine
import AppKit
import Foundation
import MCPServer
import MCPTools
import os
import ScreenCapture

@MainActor
public final class AppDelegate: NSObject, NSApplicationDelegate {
    public let appState = AppState()
    private var httpServer: HTTPServer?
    private let publishedToken = OSAllocatedUnfairLock<String?>(initialState: nil)
    private let launchedAt = Date()
    /// Reopen events this soon after launch are ignored so concurrent background `open -g`
    /// launches never pop the window in front of the user.
    public static let reopenGrace: TimeInterval = 15

    public override init() {
        super.init()
    }

    public func applicationDidFinishLaunching(_ notification: Notification) {
        AXElement.installProcessWideTimeoutFloor()

        SetupManager.setup()

        appState.updatePermissions()
        if !appState.accessibilityGranted {
            PermissionChecker.requestAccessibility()
        }
        if !appState.screenRecordingGranted {
            PermissionChecker.requestScreenRecording()
        }
        if !appState.accessibilityGranted || !appState.screenRecordingGranted {
            showMainWindow()
        }
        appState.startPermissionPolling()

        Task {
            await startServer()
        }
    }

    public func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        guard Date().timeIntervalSince(launchedAt) > Self.reopenGrace else { return false }
        let visible = flag && NSApplication.shared.windows.contains { $0.isVisible && !WebKitOffscreenWindow.isOffscreenPage($0) }
        if !visible { showMainWindow() }
        return true
    }

    private func showMainWindow() {
        NSApplication.shared.activate(ignoringOtherApps: true)
        if let window = NSApplication.shared.windows.first(where: { $0.identifier?.rawValue == "main" }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    public func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    public func applicationWillTerminate(_ notification: Notification) {
        RecordingShutdown.finalizeActiveRecording()
        appState.stopPermissionPolling()
        SetupManager.removeEndpointFiles(ifOwnedBy: publishedToken.withLock { $0 })
        BackendLifecycle.shutdown()
        Task { await httpServer?.stop() }
    }

    private func startServer() async {
        let toolRegistry = ToolRegistry()
        let appState = self.appState
        appState.desktopToolCount = toolRegistry.listTools().count
        let publishedToken = self.publishedToken
        let protocolHandler = MCPProtocolHandler(
            toolProvider: toolRegistry,
            onToolComplete: { name, succeeded, durationMs in
                Task { @MainActor in
                    appState.recordToolCall(name, succeeded: succeeded, durationMs: durationMs)
                }
            }
        )

        let server = HTTPServer { data, clientId -> Data? in
            await protocolHandler.handleRequest(data, clientId: clientId)
        }
        self.httpServer = server

        await server.setPortChangeHandler { port, token in
            SetupManager.writeEndpoint(port: port, token: token)
            publishedToken.withLock { $0 = token }
            Task { @MainActor in
                appState.isServerRunning = true
                appState.serverPort = port
            }
        }

        await server.setFailureHandler {
            let token = publishedToken.withLock { current -> String? in
                let prev = current
                current = nil
                return prev
            }
            SetupManager.removeEndpointFiles(ifOwnedBy: token)
            Task { @MainActor in
                appState.isServerRunning = false
                appState.serverPort = 0
                appState.serverStartedAt = nil
            }
        }

        do {
            let port = try await server.start()
            let token = await server.authToken
            SetupManager.writeEndpoint(port: port, token: token)
            publishedToken.withLock { $0 = token }
            appState.isServerRunning = true
            appState.serverPort = port
            appState.serverStartedAt = Date()
            print("AgentController MCP server running on port \(port)")
        } catch {
            FileHandle.standardError.write(Data("Failed to start MCP server: \(error)\n".utf8))
            appState.isServerRunning = false
        }
    }
}
