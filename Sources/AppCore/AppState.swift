import AccessibilityEngine
import AppKit
import Foundation
import SwiftUI

@Observable
@MainActor
public final class AppState {
    public var isServerRunning = false
    public var serverPort: UInt16 = 0
    public var requestCount = 0
    public var lastRequestTime: Date?
    public var lastToolName: String?
    /// When the MCP server last came up, driving the uptime readout.
    public var serverStartedAt: Date?
    /// Refreshed with the permission poll so System Settings changes stay visible.
    public var defaultBrowserName: String
    /// Registered desktop and bundled iOS tool counts shown in the studio metrics strip.
    public var desktopToolCount = 52
    public var iosToolCount = 36
    /// Live MCP registration status for supported harnesses.
    public var antigravityStatus = SetupManager.ClientStatus(desktopRegistered: false, iosRegistered: false)
    public var claudeCodeStatus = SetupManager.ClientStatus(desktopRegistered: false, iosRegistered: false)
    public var installingClient: SetupManager.ClientIntegration?
    public var installFeedback: SetupManager.InstallOutcome?
    /// Newest first, capped at `recentCallLimit`; the activity feed in both windows.
    public var recentCalls: [ToolCall] = []
    public static let recentCallLimit = 10

    public struct ToolCall: Identifiable, Equatable, Sendable {
        public let id = UUID()
        public let name: String
        public let at: Date
        public let succeeded: Bool
        public let durationMs: Int?

        public init(name: String, at: Date, succeeded: Bool = true, durationMs: Int? = nil) {
            self.name = name
            self.at = at
            self.succeeded = succeeded
            self.durationMs = durationMs
        }
    }

    public var accessibilityGranted = false
    public var screenRecordingGranted = false
    /// UI mirror of `FocusGuard` (the engine-side source of truth read by the tool dispatcher).
    public var focusGuardEnabled = FocusGuard.isEnabled {
        didSet { FocusGuard.setEnabled(focusGuardEnabled) }
    }

    private var permissionTimer: Timer?
    private var currentPollInterval: TimeInterval?
    /// True once at least one poll tick has run; used to back off the timer.
    private var didFirstPoll = false

    private let checkAccessibility: @Sendable () -> Bool
    private let checkScreenRecording: @Sendable () -> Bool
    private let resolveDefaultBrowser: @Sendable () -> String
    private let checkClientStatus: @Sendable (SetupManager.ClientIntegration) -> SetupManager.ClientStatus
    private let runClientInstaller: @Sendable (SetupManager.ClientIntegration) async -> SetupManager.InstallOutcome

    public init(
        checkAccessibility: @escaping @Sendable () -> Bool = { PermissionChecker.isAccessibilityGranted },
        checkScreenRecording: @escaping @Sendable () -> Bool = { PermissionChecker.isScreenRecordingGranted },
        resolveDefaultBrowser: @escaping @Sendable () -> String = { AppState.systemDefaultBrowserName() },
        checkClientStatus: @escaping @Sendable (SetupManager.ClientIntegration) -> SetupManager.ClientStatus = {
            SetupManager.shared.clientStatus(for: $0)
        },
        runClientInstaller: @escaping @Sendable (SetupManager.ClientIntegration) async -> SetupManager.InstallOutcome = {
            await SetupManager.shared.runInstaller(for: $0)
        }
    ) {
        self.checkAccessibility = checkAccessibility
        self.checkScreenRecording = checkScreenRecording
        self.resolveDefaultBrowser = resolveDefaultBrowser
        self.checkClientStatus = checkClientStatus
        self.runClientInstaller = runClientInstaller
        self.defaultBrowserName = resolveDefaultBrowser()
    }

    /// Resolves the system default HTTP browser display name directly via NSWorkspace
    /// without coupling `AppState` to `MCPTools`.
    public nonisolated static func systemDefaultBrowserName() -> String {
        guard let probe = URL(string: "https://example.com"),
              let appURL = NSWorkspace.shared.urlForApplication(toOpen: probe) else {
            return "-"
        }
        if let bundle = Bundle(url: appURL),
           let display = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
            ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String),
           !display.isEmpty {
            return display
        }
        return appURL.deletingPathExtension().lastPathComponent
    }

    /// Records a completed MCP tool call for telemetry rendered in StatusView / MenuBarView.
    public func recordToolCall(_ name: String, succeeded: Bool = true, durationMs: Int? = nil, at now: Date = Date()) {
        requestCount += 1
        lastToolName = name
        lastRequestTime = now
        recentCalls.insert(ToolCall(name: name, at: now, succeeded: succeeded, durationMs: durationMs), at: 0)
        if recentCalls.count > Self.recentCallLimit {
            recentCalls.removeLast(recentCalls.count - Self.recentCallLimit)
        }
    }

    public func clearRecentCalls() {
        recentCalls.removeAll()
    }

    public func refreshClientStatus() {
        let checker = checkClientStatus
        Task.detached(priority: .utility) { [weak self] in
            let agy = checker(.antigravity)
            let claude = checker(.claudeCode)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.antigravityStatus = agy
                self.claudeCodeStatus = claude
            }
        }
    }

    public func installClient(_ client: SetupManager.ClientIntegration) {
        guard installingClient == nil else { return }
        installingClient = client
        installFeedback = nil
        let installer = runClientInstaller
        let checker = checkClientStatus
        Task.detached(priority: .userInitiated) { [weak self] in
            let outcome = await installer(client)
            let agy = checker(.antigravity)
            let claude = checker(.claudeCode)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.installingClient = nil
                self.installFeedback = outcome
                self.antigravityStatus = agy
                self.claudeCodeStatus = claude
            }
        }
    }

    public func updatePermissions() {
        accessibilityGranted = checkAccessibility()
        screenRecordingGranted = checkScreenRecording()
        defaultBrowserName = resolveDefaultBrowser()
        refreshClientStatus()

        // Keep a lightweight 60s background cadence even after both grants succeed so
        // TCC revocations and default-browser changes are still reflected without busy polling.
        if accessibilityGranted && screenRecordingGranted {
            if permissionTimer != nil && currentPollInterval != 60.0 {
                scheduleTimer(interval: 60.0)
            }
        } else if didFirstPoll {
            if currentPollInterval != 10.0 {
                scheduleTimer(interval: 10.0)
            }
        }
    }

    public func startPermissionPolling() {
        didFirstPoll = false
        scheduleTimer(interval: 2.0)
    }

    private func scheduleTimer(interval: TimeInterval) {
        permissionTimer?.invalidate()
        currentPollInterval = interval
        permissionTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.didFirstPoll = true
                self.updatePermissions()
            }
        }
    }

    public func stopPermissionPolling() {
        permissionTimer?.invalidate()
        permissionTimer = nil
        currentPollInterval = nil
    }
}
