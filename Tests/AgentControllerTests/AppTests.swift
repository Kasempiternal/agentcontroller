import AccessibilityEngine
import CoreJSON
import Foundation
import os
import XCTest
@testable import AppCore
@testable import ScreenCapture

final class AppTests: XCTestCase {

    private func tempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ac-app-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - CoreJSON OnceLatch primitives

    func testOnceFlagClaimsExactlyOnce() {
        let flag = OnceFlag()
        XCTAssertFalse(flag.isClaimed)
        XCTAssertTrue(flag.claim())
        XCTAssertTrue(flag.isClaimed)
        XCTAssertFalse(flag.claim())
    }

    func testOnceLatchResumesOnceUnderConcurrentCallers() async {
        let value = await withCheckedContinuation { (continuation: CheckedContinuation<Int, Never>) in
            let latch = OnceLatch(continuation)
            DispatchQueue.concurrentPerform(iterations: 32) { i in
                latch.resume(i)
            }
        }
        XCTAssertTrue((0..<32).contains(value))
    }

    func testOnceThrowingLatchResumesOnce() async throws {
        struct SampleError: Error {}
        let ok: Int = try await withCheckedThrowingContinuation { continuation in
            let latch = OnceThrowingLatch(continuation)
            XCTAssertTrue(latch.resume(returning: 42))
            XCTAssertFalse(latch.resume(throwing: SampleError()))
        }
        XCTAssertEqual(ok, 42)
    }

    // MARK: - Atomic endpoint & SetupManager

    func testAtomicEndpointRoundTripAndPermissions() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let manager = SetupManager(baseDir: dir, bundleContents: dir.appendingPathComponent("Contents"))
        manager.writeEndpoint(port: 54321, token: "tok-abc", pid: 4242)

        let record = try XCTUnwrap(AgentControllerPaths.readEndpoint(from: manager.endpointFile))
        XCTAssertEqual(record, EndpointRecord(port: 54321, token: "tok-abc", pid: 4242))

        let attrs = try FileManager.default.attributesOfItem(atPath: manager.endpointFile.path)
        XCTAssertEqual(attrs[.posixPermissions] as? Int, 0o600)

        // Ownership check: wrong token must leave the endpoint intact.
        manager.removeEndpointFiles(ifOwnedBy: "wrong-token")
        XCTAssertTrue(FileManager.default.fileExists(atPath: manager.endpointFile.path))

        // Matching token removes it cleanly.
        manager.removeEndpointFiles(ifOwnedBy: "tok-abc")
        XCTAssertFalse(FileManager.default.fileExists(atPath: manager.endpointFile.path))
    }

    func testSetupManagerInstallsBundledCLIAtomically() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let home = dir.appendingPathComponent("home", isDirectory: true)
        let bundleContents = dir.appendingPathComponent("App.app/Contents", isDirectory: true)
        let helpers = bundleContents.appendingPathComponent("Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: helpers, withIntermediateDirectories: true)

        let cliV1 = Data("#!/bin/sh\necho v1\n".utf8)
        let cliV2 = Data("#!/bin/sh\necho v2\n".utf8)
        let bundledCLI = helpers.appendingPathComponent("agentcontroller")
        try cliV1.write(to: bundledCLI)

        let manager = SetupManager(baseDir: home, bundleContents: bundleContents)
        manager.installBundledCLI()
        XCTAssertEqual(try Data(contentsOf: manager.cliBinary), cliV1)
        let perms = try FileManager.default.attributesOfItem(atPath: manager.cliBinary.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o755)

        // Updating the bundle binary swaps via atomic rename.
        try cliV2.write(to: bundledCLI)
        manager.installBundledCLI()
        XCTAssertEqual(try Data(contentsOf: manager.cliBinary), cliV2)
    }

    func testSetupManagerReplacesDirectoryAtomicallyAndSkipsWhenUnchanged() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let home = dir.appendingPathComponent("home", isDirectory: true)
        let source = dir.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try "stamp-1".write(to: source.appendingPathComponent(".bundle-stamp"), atomically: true, encoding: .utf8)

        let manager = SetupManager(baseDir: home, bundleContents: dir)
        let target = home.appendingPathComponent("ios-server", isDirectory: true)
        manager.replaceDirectory(target, with: source, unlessSame: ".bundle-stamp")
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent(".bundle-stamp"), encoding: .utf8), "stamp-1")

        // Adding a marker inside target proves a repeat with identical stamp skips replacement.
        let keepMarker = target.appendingPathComponent("keep.txt")
        try "kept".write(to: keepMarker, atomically: true, encoding: .utf8)
        manager.replaceDirectory(target, with: source, unlessSame: ".bundle-stamp")
        XCTAssertTrue(FileManager.default.fileExists(atPath: keepMarker.path))

        // Changing stamp triggers full replacement.
        try "stamp-2".write(to: source.appendingPathComponent(".bundle-stamp"), atomically: true, encoding: .utf8)
        manager.replaceDirectory(target, with: source, unlessSame: ".bundle-stamp")
        XCTAssertEqual(try String(contentsOf: target.appendingPathComponent(".bundle-stamp"), encoding: .utf8), "stamp-2")
        XCTAssertFalse(FileManager.default.fileExists(atPath: keepMarker.path))
    }

    // MARK: - AppState

    @MainActor
    func testAppStateRecordsToolCallsWithCapAndUpdatesPermissions() {
        struct MockState: Sendable {
            var ax = false
            var sr = false
            var browser = "Safari"
        }
        let mock = OSAllocatedUnfairLock(initialState: MockState())
        let state = AppState(
            checkAccessibility: { mock.withLock { $0.ax } },
            checkScreenRecording: { mock.withLock { $0.sr } },
            resolveDefaultBrowser: { mock.withLock { $0.browser } }
        )
        XCTAssertEqual(state.defaultBrowserName, "Safari")

        for i in 1...12 {
            state.recordToolCall("tool_\(i)", succeeded: i % 2 == 0, durationMs: i * 15)
        }
        XCTAssertEqual(state.requestCount, 12)
        XCTAssertEqual(state.lastToolName, "tool_12")
        XCTAssertEqual(state.recentCalls.count, AppState.recentCallLimit)
        XCTAssertEqual(state.recentCalls.first?.name, "tool_12")
        XCTAssertEqual(state.recentCalls.first?.succeeded, true)
        XCTAssertEqual(state.recentCalls.first?.durationMs, 180)

        state.clearRecentCalls()
        XCTAssertTrue(state.recentCalls.isEmpty)
        XCTAssertEqual(state.requestCount, 12)

        mock.withLock {
            $0.ax = true
            $0.sr = true
            $0.browser = "Google Chrome"
        }
        state.updatePermissions()
        XCTAssertTrue(state.accessibilityGranted)
        XCTAssertTrue(state.screenRecordingGranted)
        XCTAssertEqual(state.defaultBrowserName, "Google Chrome")
        state.stopPermissionPolling()
    }

    func testClientStatusDetectsAntigravityAndClaudeConfigs() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let baseDir = dir.appendingPathComponent(".agentcontroller", isDirectory: true)
        let manager = SetupManager(baseDir: baseDir, bundleContents: dir)
        let cli = manager.cliBinary.path
        let ios = manager.iosServerDir.appendingPathComponent("dist/cli.js").path

        // Absent configs report not connected.
        XCTAssertEqual(
            manager.clientStatus(for: .antigravity, homeDir: dir),
            .init(desktopRegistered: false, iosRegistered: false, kitConfigured: false)
        )
        XCTAssertEqual(
            manager.clientStatus(for: .claudeCode, homeDir: dir),
            .init(desktopRegistered: false, iosRegistered: false, kitConfigured: false)
        )

        // Antigravity MCP config without hook/rule reports kitConfigured == false.
        let agyConfigDir = dir.appendingPathComponent(".gemini/config", isDirectory: true)
        try FileManager.default.createDirectory(at: agyConfigDir, withIntermediateDirectories: true)
        let agyJSON = """
        {
          "mcpServers": {
            "agentcontroller": { "command": "\(cli)", "args": ["mcp"], "disabled": false },
            "agentcontroller-ios": { "command": "node", "args": ["\(ios)"], "disabled": false }
          }
        }
        """
        try agyJSON.write(to: agyConfigDir.appendingPathComponent("mcp_config.json"), atomically: true, encoding: .utf8)
        let mcpOnly = manager.clientStatus(for: .antigravity, homeDir: dir)
        XCTAssertEqual(mcpOnly, .init(desktopRegistered: true, iosRegistered: true, kitConfigured: false))
        XCTAssertFalse(mcpOnly.isConnected)

        // Adding Antigravity rule and focus-guard hook marks kitConfigured == true.
        let agyRulesDir = agyConfigDir.appendingPathComponent("rules", isDirectory: true)
        try FileManager.default.createDirectory(at: agyRulesDir, withIntermediateDirectories: true)
        try "# rule\n".write(to: agyRulesDir.appendingPathComponent("agentcontroller-autonomy.md"), atomically: true, encoding: .utf8)
        let agyHooksJSON = """
        {
          "agentcontroller-focus-guard": {
            "PreToolUse": [{ "matcher": "run_command", "hooks": [{ "type": "command", "command": "python3 focus-guard.py" }] }]
          }
        }
        """
        try agyHooksJSON.write(to: agyConfigDir.appendingPathComponent("hooks.json"), atomically: true, encoding: .utf8)
        let fullAgy = manager.clientStatus(for: .antigravity, homeDir: dir)
        XCTAssertEqual(fullAgy, .init(desktopRegistered: true, iosRegistered: true, kitConfigured: true))
        XCTAssertTrue(fullAgy.isConnected)

        // Disabled Antigravity desktop entry must report disconnected.
        let agyDisabledJSON = """
        {
          "mcpServers": {
            "agentcontroller": { "command": "\(cli)", "args": ["mcp"], "disabled": true }
          }
        }
        """
        try agyDisabledJSON.write(to: agyConfigDir.appendingPathComponent("mcp_config.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(
            manager.clientStatus(for: .antigravity, homeDir: dir),
            .init(desktopRegistered: false, iosRegistered: false, kitConfigured: true)
        )

        // Claude Code config with desktop, hook, and skill.
        let claudeJSON = """
        {
          "mcpServers": {
            "agentcontroller": { "type": "stdio", "command": "\(cli)", "args": ["mcp"], "env": {} }
          }
        }
        """
        try claudeJSON.write(to: dir.appendingPathComponent(".claude.json"), atomically: true, encoding: .utf8)
        let claudeSkillDir = dir.appendingPathComponent(".claude/skills/agentcontroller", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeSkillDir, withIntermediateDirectories: true)
        try "# skill\n".write(to: claudeSkillDir.appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        let claudeSettings = """
        {
          "hooks": {
            "PreToolUse": [{ "matcher": "Bash", "hooks": [{ "type": "command", "command": "python3 focus-guard.py" }] }]
          }
        }
        """
        try claudeSettings.write(to: dir.appendingPathComponent(".claude/settings.json"), atomically: true, encoding: .utf8)
        XCTAssertEqual(
            manager.clientStatus(for: .claudeCode, homeDir: dir),
            .init(desktopRegistered: true, iosRegistered: false, kitConfigured: true)
        )
    }

    @MainActor
    func testAppStateInstallClientRunsOffMainActorAndUpdatesFeedback() async {
        let ranCheckerOffMain = OSAllocatedUnfairLock(initialState: false)
        let state = AppState(
            checkAccessibility: { true },
            checkScreenRecording: { true },
            resolveDefaultBrowser: { "Safari" },
            checkClientStatus: { client in
                if !Thread.isMainThread { ranCheckerOffMain.withLock { $0 = true } }
                return client == .antigravity
                    ? .init(desktopRegistered: true, iosRegistered: true, kitConfigured: true)
                    : .init(desktopRegistered: false, iosRegistered: false, kitConfigured: false)
            },
            runClientInstaller: { client in
                .init(succeeded: true, summary: "\(client.displayName) synced.")
            }
        )
        state.installClient(.antigravity)
        for _ in 0..<50 where state.installingClient != nil {
            try? await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertNil(state.installingClient)
        XCTAssertEqual(state.installFeedback, .init(succeeded: true, summary: "Antigravity synced."))
        XCTAssertTrue(state.antigravityStatus.isConnected)
        XCTAssertTrue(ranCheckerOffMain.withLock { $0 })
    }

    func testDurationFormatter() {
        XCTAssertEqual(Formatters.duration(0), "0ms")
        XCTAssertEqual(Formatters.duration(42), "42ms")
        XCTAssertEqual(Formatters.duration(999), "999ms")
        XCTAssertEqual(Formatters.duration(1_250), "1.2s")
        XCTAssertEqual(Formatters.duration(12_400), "12s")
    }

    func testAXExecutorRoutesSelfPIDToMainThreadAndExternalPIDOffMain() async {
        let onMainForSelf = await AXExecutor.app(getpid()).run { Thread.isMainThread }
        XCTAssertTrue(onMainForSelf, "In-process AX calls must run on MainActor to avoid AppKit/SwiftUI ABBA deadlocks")

        let externalPID: pid_t = getpid() == 1 ? 2 : 1
        let onMainForExternal = await AXExecutor.app(externalPID).run { Thread.isMainThread }
        XCTAssertFalse(onMainForExternal, "External-process AX calls must stay off the main thread")
    }

    // MARK: - WindowRecorder uniqueness & retention

    func testUniqueRecordingURLAndPruning() throws {
        guard #available(macOS 15.0, *) else { return }
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let a = WindowRecorder.uniqueRecordingURL(in: dir, now: now)
        let b = WindowRecorder.uniqueRecordingURL(in: dir, now: now)
        XCTAssertNotEqual(a, b, "recordings started within the same millisecond must not collide")

        for i in 0..<5 {
            let file = dir.appendingPathComponent("rec-\(i).mov")
            try Data("x".utf8).write(to: file)
            try FileManager.default.setAttributes(
                [.modificationDate: Date(timeIntervalSince1970: Double(1000 + i))],
                ofItemAtPath: file.path
            )
        }
        WindowRecorder.pruneOldRecordings(in: dir, keepLast: 2)
        let remaining = try FileManager.default.contentsOfDirectory(atPath: dir.path).sorted()
        XCTAssertEqual(remaining, ["rec-3.mov", "rec-4.mov"])
    }
}
