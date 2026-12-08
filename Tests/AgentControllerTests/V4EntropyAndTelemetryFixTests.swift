import XCTest
import AppKit
import CoreJSON
import AccessibilityEngine
import MCPServer
@testable import MCPTools
#if canImport(Darwin)
import Darwin
#endif

/// Regression and behavior tests for AgentController v4.0.0 entropy reduction and telemetry fixes.
final class V4EntropyAndTelemetryFixTests: XCTestCase {

    // MARK: - type_text {append: true}

    func testTypeTextAppendSkipsAXValueReplace() {
        XCTAssertFalse(InteractionTools.shouldAttemptAXValueReplace(append: true),
                       "append:true must skip kAXValueAttribute overwrite so existing text is preserved")
        XCTAssertTrue(InteractionTools.shouldAttemptAXValueReplace(append: false))
        XCTAssertEqual(
            InteractionTools.clearDecision(append: true, role: "AXTextField", focusConfirmed: true),
            .notRequested
        )
    }

    // MARK: - pid alias & TargetIdentity

    func testTargetIdentityAcceptsIntegerAndStringPIDAlias() {
        let intPID = TargetIdentity.from(arguments: .object(["pid": .int(4242)]))
        XCTAssertEqual(intPID?.kind, .processID)
        XCTAssertEqual(intPID?.pid, 4242)

        let strPID = TargetIdentity.from(arguments: .object(["pid": .string("4242")]))
        XCTAssertEqual(strPID?.kind, .processID)
        XCTAssertEqual(strPID?.pid, 4242)

        let intApp = TargetIdentity.from(arguments: .object(["app": .int(4242)]))
        XCTAssertEqual(intApp?.kind, .processID)
        XCTAssertEqual(intApp?.pid, 4242)
    }

    func testResolvePIDAcceptsOwnPIDAliasAndAutoResolvesFromAXHandle() async throws {
        let runningPID = await MainActor.run {
            AppManager.listRunningApps().first?.pid
        }
        let targetPID = try XCTUnwrap(runningPID, "no running macOS app found for PID resolution test")

        let viaInt = try await JSONValue.object(["pid": .int(Int(targetPID))]).resolvePID()
        XCTAssertEqual(viaInt, targetPID)

        let viaStr = try await JSONValue.object(["pid": .string(String(targetPID))]).resolvePID()
        XCTAssertEqual(viaStr, targetPID)

        let appEl = AXElement.application(pid: targetPID)
        let ids = await HandleRegistry.shared.replaceAX(with: [appEl], fingerprints: [nil], pid: targetPID)
        let handleID = try XCTUnwrap(ids.first)
        defer { Task { await ElementHandleStore.shared.evict(pid: targetPID) } }

        // Calling with elementId alone auto-resolves the owning PID.
        let resolvedPID = try await JSONValue.object(["elementId": .string(handleID)]).resolvePID()
        XCTAssertEqual(resolvedPID, targetPID)

        // Passing a mismatched expectedPID must reject the handle as stale.
        let mismatch = await HandleRegistry.shared.lookupAX(handleID, expectedPID: targetPID + 1)
        if case .stale = mismatch {} else {
            XCTFail("expected stale for mismatched expectedPID, got \(mismatch)")
        }
    }

    func testRetiredRoutedHandleReturnsConsistentStaleErrorInsteadOfFallingThrough() async throws {
        let scope = RoutedScope.cdp("https://stale-check.test/\(UUID().uuidString)")
        let ref = RoutedRef.cdp(sessionKey: "k", document: "d", backendNodeId: 7, role: "button", label: "Go")
        let ids = await HandleRegistry.shared.replace(refs: [ref], scope: scope)
        let id = try XCTUnwrap(ids.first)
        await HandleRegistry.shared.evict(scope: scope)

        let resolution = try await TargetResolver.resolve(name: "click", arguments: .object(["elementId": .string(id)]))
        guard case .staleHandle(let message) = resolution else {
            return XCTFail("expected .staleHandle for retired CDP id, got \(resolution)")
        }
        XCTAssertTrue(message.contains(id), message)
        XCTAssertTrue(message.lowercased().contains("stale"), message)
    }

    // MARK: - Per-origin CodeExecConsent

    func testCodeExecConsentIsScopedPerOriginOnWebAndGlobalOnBlender() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ac-consent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("consent.json").path
        let saved = ProcessInfo.processInfo.environment["AGENTCONTROLLER_CONSENT_PATH"]
        setenv("AGENTCONTROLLER_CONSENT_PATH", path, 1)
        defer {
            if let saved { setenv("AGENTCONTROLLER_CONSENT_PATH", saved, 1) } else { unsetenv("AGENTCONTROLLER_CONSENT_PATH") }
            try? FileManager.default.removeItem(at: dir)
        }

        let store = CodeExecConsent()
        let localA = CodeExecConsent.scopeKey(backend: "webkit", urlString: "http://127.0.0.1:3000/dashboard")
        let localB = CodeExecConsent.scopeKey(backend: "webkit", urlString: "http://127.0.0.1:4000/admin")
        let remote = CodeExecConsent.scopeKey(backend: "webkit", urlString: "https://example.com/app")
        XCTAssertEqual(localA, "webkit:http://127.0.0.1:3000")
        XCTAssertNotEqual(localA, localB)
        XCTAssertNotEqual(localA, remote)
        XCTAssertEqual(CodeExecConsent.scopeKey(backend: "webkit", urlString: "data:text/html,hi"), "webkit:data")
        XCTAssertEqual(CodeExecConsent.scopeKey(backend: "cdp", urlString: "blob:https://example.com/123"), "cdp:blob")
        XCTAssertEqual(CodeExecConsent.scopeKey(backend: "cdp", urlString: "file:///tmp/a.html"), "cdp:file")
        XCTAssertEqual(CodeExecConsent.scopeKey(backend: "webkit", urlString: "about:blank"), "webkit:about")
        XCTAssertEqual(CodeExecConsent.scopeKey(backend: "cdp", urlString: nil), "cdp:unknown")
        XCTAssertEqual(CodeExecConsent.scopeKey(backend: "webkit", urlString: "   "), "webkit:unknown")
        XCTAssertEqual(CodeExecConsent.scopeKey(backend: "bpy", urlString: nil), "bpy")

        XCTAssertThrowsError(try store.require(
            backend: "webkit",
            urlString: "http://127.0.0.1:3000/dashboard",
            arguments: .object([:]),
            detail: "JavaScript"
        ))
        try store.require(
            backend: "webkit",
            urlString: "http://127.0.0.1:3000/dashboard",
            arguments: .object(["consent": .bool(true)]),
            detail: "JavaScript"
        )
        // Same origin passes without re-asking.
        XCTAssertNoThrow(try store.require(
            backend: "webkit",
            urlString: "http://127.0.0.1:3000/other-page",
            arguments: .object([:]),
            detail: "JavaScript"
        ))
        // Different port or host still requires explicit consent.
        XCTAssertThrowsError(try store.require(
            backend: "webkit",
            urlString: "http://127.0.0.1:4000/admin",
            arguments: .object([:]),
            detail: "JavaScript"
        ))
        XCTAssertThrowsError(try store.require(
            backend: "webkit",
            urlString: "https://example.com/app",
            arguments: .object([:]),
            detail: "JavaScript"
        ))
    }

    func testCDPRunAppCodePreflightsConsentBeforeTouchingBrowser() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ac-cdp-consent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("consent.json").path
        let saved = ProcessInfo.processInfo.environment["AGENTCONTROLLER_CONSENT_PATH"]
        setenv("AGENTCONTROLLER_CONSENT_PATH", path, 1)
        let fake = try FakeDebugPortServer()
        try fake.start()
        defer {
            fake.stop()
            if let saved { setenv("AGENTCONTROLLER_CONSENT_PATH", saved, 1) } else { unsetenv("AGENTCONTROLLER_CONSENT_PATH") }
            try? FileManager.default.removeItem(at: dir)
        }

        let identity = TargetIdentity(raw: "https://unconsented.example/admin")
            .routed(pageHint: nil, headless: false, attachedPort: fake.port)
        let reply = await BackendRouter.dispatchCDP(
            name: "run_app_code",
            arguments: .object(["code": .string("document.title")]),
            identity: identity
        )
        XCTAssertEqual(reply["isError"]?.boolValue, true)
        let errText = reply["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertTrue(errText.contains("cdp:https://unconsented.example"), errText)
        XCTAssertEqual(fake.connections, 0, "unconsented CDP run_app_code must refuse before connecting to Chrome")
    }

    // MARK: - WebJS async wrapper, error envelope, truncation, outputPath

    func testWebJSStatementDetectionAndEnvelopeUnwrap() throws {
        XCTAssertFalse(WebJS.looksLikeStatements("1 + 2"))
        XCTAssertFalse(WebJS.looksLikeStatements("document.title"))
        XCTAssertFalse(WebJS.looksLikeStatements("await fetch('/api').then(r => r.json())"))
        XCTAssertTrue(WebJS.looksLikeStatements("return 42"))
        XCTAssertTrue(WebJS.looksLikeStatements("const x = 1; return x + 1"))
        XCTAssertTrue(WebJS.looksLikeStatements("let a = 1\nreturn a"))

        let okValue = try WebJS.unwrapEnvelope(.object(["ok": .bool(true), "value": .int(99)]))
        XCTAssertEqual(okValue, .int(99))

        XCTAssertThrowsError(try WebJS.unwrapEnvelope(.object([
            "ok": .bool(false),
            "error": .object([
                "name": .string("TypeError"),
                "message": .string("cannot read property 'foo'"),
                "line": .int(3),
                "column": .int(12),
                "stack": .string("TypeError: cannot read property 'foo'\n    at fn:3:12"),
            ]),
        ]))) { error in
            XCTAssertTrue(error.localizedDescription.contains("TypeError"), "\(error)")
            XCTAssertTrue(error.localizedDescription.contains("cannot read property 'foo'"), "\(error)")
        }
    }

    func testWebJSFormatCodeResultCapsOutputAndSupportsOutputPath() throws {
        let big = JSONValue.string(String(repeating: "x", count: 60_000))
        let capped = try WebJS.formatCodeResult(backend: "webkit", value: big, arguments: .object(["maxOutputBytes": .int(2048)]))
        let text = try XCTUnwrap(capped["content"]?.arrayValue?.first?["text"]?.stringValue)
        let payload = try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        XCTAssertEqual(payload["truncated"]?.boolValue, true)
        XCTAssertEqual(payload["maxOutputBytes"]?.intValue, 2048)
        XCTAssertGreaterThan(payload["totalBytes"]?.intValue ?? 0, 50_000)

        let outFile = FileManager.default.temporaryDirectory
            .appendingPathComponent("ac-code-out-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: outFile) }
        let saved = try WebJS.formatCodeResult(
            backend: "cdp",
            value: big,
            arguments: .object(["outputPath": .string(outFile.path), "maxOutputBytes": .int(2048)])
        )
        let savedText = try XCTUnwrap(saved["content"]?.arrayValue?.first?["text"]?.stringValue)
        let savedPayload = try JSONDecoder().decode(JSONValue.self, from: Data(savedText.utf8))
        XCTAssertEqual(savedPayload["path"]?.stringValue, outFile.path)
        XCTAssertEqual(savedPayload["truncated"]?.boolValue, false)
        XCTAssertNil(savedPayload["result"], "oversized result is written to outputPath without inline bloat")
        let onDisk = try Data(contentsOf: outFile)
        XCTAssertGreaterThan(onDisk.count, 50_000)
    }

    func testBlenderPythonJSONLiteralEscapesSpecialCharactersSafely() throws {
        let nasty = "Cube's \"mesh\" \\ line1\nline2"
        let literal = try BackendRouter.pythonJSONLiteral(nasty)
        XCTAssertTrue(literal.hasPrefix("\"") && literal.hasSuffix("\""))
        XCTAssertFalse(literal.contains("\n"))
        let decoded = try JSONDecoder().decode(String.self, from: Data(literal.utf8))
        XCTAssertEqual(decoded, nasty)
    }

    // MARK: - Fail-closed enum/option parsing & Chrome/Edge port isolation

    func testFailClosedValidatorsAndExtremeScrollDeltas() async throws {
        XCTAssertEqual(ScrollTools.parseDelta(.double(1e300)), Int32.max)
        XCTAssertEqual(ScrollTools.parseDelta(.double(-1e300)), Int32.min)
        XCTAssertNil(ScrollTools.parseDelta(.double(.nan)))
        XCTAssertNil(ScrollTools.parseDelta(.double(.infinity)))

        XCTAssertEqual(try ScrollTools.parseDirection(.object(["direction": .string("UP")])), "up")
        XCTAssertThrowsError(try ScrollTools.parseDirection(.object(["direction": .string("sideways")])))

        XCTAssertNoThrow(try SearchScope.validate(.object(["scope": .string("window")])))
        XCTAssertThrowsError(try SearchScope.validate(.object(["scope": .string("desktop")])))

        XCTAssertEqual(try SearchScope.parseSnapshotMode(.object(["mode": .string("all")])), false)
        XCTAssertEqual(try SearchScope.parseSnapshotMode(.object(["mode": .string("interactive")])), true)
        XCTAssertThrowsError(try SearchScope.parseSnapshotMode(.object(["mode": .string("full")])))

        XCTAssertThrowsError(try CaptureTools.parseEncodingParams(from: .object(["format": .string("webp")])))
        XCTAssertEqual(try CaptureTools.parseEncodingParams(from: .object(["format": .string("png")])).format, .png)

        let unknownBrowser = try await TargetResolver.resolve(name: "snapshot", arguments: .object(["browser": .string("notabrowser")]))
        if case .failed = unknownBrowser {} else {
            XCTFail("expected unknown browser without url to fail closed, got \(unknownBrowser)")
        }

        let headlessFile = try await TargetResolver.resolve(
            name: "open_url",
            arguments: .object(["url": .string("file:///etc/hosts"), "headless": .bool(true)])
        )
        if case .failed = headlessFile {} else {
            XCTFail("expected headless file:// open_url to refuse instead of falling through to NSWorkspace, got \(headlessFile)")
        }
    }

    func testChromeLauncherPortHintDoesNotCrossBrowsers() async throws {
        XCTAssertEqual(BrowserResolver.canonicalBundleId(for: "Microsoft Edge"), "com.microsoft.edgemac")
        XCTAssertEqual(BrowserResolver.canonicalBundleId(for: "chrome"), "com.google.Chrome")
        XCTAssertEqual(BrowserResolver.canonicalBundleId(for: "com.brave.browser"), "com.brave.Browser")

        let fake = try FakeDebugPortServer()
        try fake.start()
        let saved = ProcessInfo.processInfo.environment[ChromeLauncher.debugPortsEnv]
        setenv(ChromeLauncher.debugPortsEnv, String(fake.port), 1)
        defer {
            fake.stop()
            if let saved { setenv(ChromeLauncher.debugPortsEnv, saved, 1) } else { unsetenv(ChromeLauncher.debugPortsEnv) }
        }

        // No browser hint probes candidatePorts and finds the fake server.
        let generic = await ChromeLauncher.findExistingDebugPort(forBundleId: nil)
        XCTAssertEqual(generic, fake.port)
        // Explicit browser hints must never fall through to an unrelated listener owning that port.
        let edge = await ChromeLauncher.findExistingDebugPort(forBundleId: "Microsoft Edge")
        let chrome = await ChromeLauncher.findExistingDebugPort(forBundleId: "com.google.Chrome")
        XCTAssertNil(edge)
        XCTAssertNil(chrome)
    }

    // MARK: - ScrollTools float deltas, WindowTools partial bounds, FlowTools.withinBudget

    func testScrollToolsAcceptsFloatDeltas() {
        XCTAssertEqual(ScrollTools.parseDelta(.double(-3.5)), -4)
        XCTAssertEqual(ScrollTools.parseDelta(.double(2.2)), 2)
        XCTAssertEqual(ScrollTools.parseDelta(.double(-0.2)), -1)
        XCTAssertEqual(ScrollTools.parseDelta(.double(0.2)), 1)
        XCTAssertEqual(ScrollTools.parseDelta(.double(0.0)), 0)
        XCTAssertEqual(ScrollTools.parseDelta(.int(-10)), -10)
        XCTAssertNil(ScrollTools.parseDelta(.string("down")))
    }

    func testWindowToolsRejectsPartialSingleAxisAndEmptyBounds() throws {
        XCTAssertThrowsError(try WindowTools.parseBoundsUpdate(.object(["x": .int(100)])))
        XCTAssertThrowsError(try WindowTools.parseBoundsUpdate(.object(["y": .int(100)])))
        XCTAssertThrowsError(try WindowTools.parseBoundsUpdate(.object(["width": .int(800)])))
        XCTAssertThrowsError(try WindowTools.parseBoundsUpdate(.object(["height": .int(600)])))
        XCTAssertThrowsError(try WindowTools.parseBoundsUpdate(.object(["width": .int(0), "height": .int(600)])))
        XCTAssertThrowsError(try WindowTools.parseBoundsUpdate(.object([:])))

        let valid = try WindowTools.parseBoundsUpdate(.object([
            "x": .int(10), "y": .int(20), "width": .int(800), "height": .int(600),
        ]))
        XCTAssertEqual(valid.position, CGPoint(x: 10, y: 20))
        XCTAssertEqual(valid.size, CGSize(width: 800, height: 600))
    }

    func testFlowToolsWithinBudgetCapsManyModerateStepsStrictly() throws {
        // 60 steps x ~1,800 bytes each = ~108 KB (> 80 KB budget).
        // v3's `sizes[index] > 2_000` stopped early and leaked the full 108 KB!
        let stepPayload = String(repeating: "a", count: 1_750)
        let steps: [JSONValue] = (0..<60).map { i in
            .object([
                "tool": .string("read_text"),
                "isError": .bool(false),
                "result": .object(["text": .string("step-\(i)-\(stepPayload)")]),
            ])
        }
        let capped = FlowTools.withinBudget(steps, budget: 40_000)
        let encoded = try JSONEncoder().encode(JSONValue.array(capped))
        XCTAssertLessThanOrEqual(encoded.count, 40_000, "withinBudget must strictly honor total budget across many small steps")
        XCTAssertEqual(capped.count, 60, "Pass 1 should preserve every step slot while truncating payloads")
    }

    // MARK: - Safari list_tabs / close_tab & per-PID forget

    func testSafariTabScriptsParseAndIsolateForgetByPID() throws {
        let us = "\u{1f}"
        let rs = "\u{1e}"
        let raw = [
            "1001\(us)0\(us)0\(us)1\(us)Docs - Home\(us)https://example.com/docs",
            "1001\(us)0\(us)1\(us)0\(us)Settings\(us)https://example.com/settings",
            "2002\(us)1\(us)0\(us)1\(us)Agent Page\(us)http://127.0.0.1:3000/",
        ].joined(separator: rs) + rs

        let tabs = SafariScripts.parseTabs(raw, agentWindowID: 2002)
        XCTAssertEqual(tabs.count, 3)
        XCTAssertEqual(tabs[0].windowIndex, 0)
        XCTAssertEqual(tabs[0].tabIndex, 0)
        XCTAssertTrue(tabs[0].active)
        XCTAssertFalse(tabs[0].isAgentWindow)
        XCTAssertEqual(tabs[0].title, "Docs - Home")
        XCTAssertEqual(tabs[0].url, "https://example.com/docs")
        XCTAssertEqual(tabs[2].windowIndex, 1)
        XCTAssertTrue(tabs[2].isAgentWindow)

        let closed = SafariScripts.parseCloseTab("1\(us)https://example.com/settings\n")
        XCTAssertEqual(closed.closed, 1)
        XCTAssertEqual(closed.url, "https://example.com/settings")
        XCTAssertEqual(SafariScripts.parseCloseTab("0\(us)").closed, 0)

        // Ensure SafariAgentWindows.forget(pid:) isolates Safari vs Safari Technology Preview.
        SafariAgentWindows.shared.removeAll()
        defer { SafariAgentWindows.shared.removeAll() }
        SafariAgentWindows.shared.set(.init(id: 101, because: .fullScreen), forPID: 1000)
        SafariAgentWindows.shared.set(.init(id: 202, because: .otherSpace), forPID: 2000)
        SafariAgentWindows.shared.forget(pid: 1000)
        XCTAssertNil(SafariAgentWindows.shared.entry(forPID: 1000))
        XCTAssertEqual(SafariAgentWindows.shared.entry(forPID: 2000)?.id, 202)
    }

    func testSafariTabScriptsCompileAgainstSafarisDictionary() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: "/Applications/Safari.app"), "Safari is not installed")
        for source in [
            SafariScripts.listTabs(applicationID: "com.apple.Safari"),
            SafariScripts.closeTab(applicationID: "com.apple.Safari"),
        ] {
            var error: NSDictionary?
            XCTAssertTrue(NSAppleScript(source: source)?.compileAndReturnError(&error) ?? false, "\(String(describing: error))")
        }
    }

    // MARK: - Live WebKit v4 fixes (non-mutating assert_not_visible, selector actions, async run_app_code, outputPath, tabs)

    @MainActor
    func testWebKitNonMutatingAssertNotVisibleSelectorActionsAsyncCodeOutputPathAndTabs() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)
        let server = try TestPageServer()
        try server.start()
        let profile = "v4\(UUID().uuidString.prefix(8))"
        let consentFile = FileManager.default.temporaryDirectory.appendingPathComponent("ac-wk-consent-\(UUID().uuidString).json")
        let savedConsent = ProcessInfo.processInfo.environment["AGENTCONTROLLER_CONSENT_PATH"]
        setenv("AGENTCONTROLLER_CONSENT_PATH", consentFile.path, 1)

        defer {
            WebKitBackend.shared.closeAll()
            server.stop()
            if let savedConsent { setenv("AGENTCONTROLLER_CONSENT_PATH", savedConsent, 1) } else { unsetenv("AGENTCONTROLLER_CONSENT_PATH") }
            try? FileManager.default.removeItem(at: consentFile)
        }
        addTeardownBlock {
            await WebKitBackend.shared.removeProfile(profile)
        }

        server.pages["/v4"] = .html("""
        <!doctype html><title>V4 Test</title><body>
        <button id="go" onclick="document.getElementById('status').textContent='clicked'">Submit Order</button>
        <input id="note" aria-label="Order Note" value="Hello">
        <p id="status">idle</p>
        </body>
        """)

        let registry = ToolRegistry()
        func run(_ tool: String, _ args: [String: JSONValue]) async throws -> JSONValue {
            try await registry.callTool(name: tool, arguments: .object(args))
        }
        func jsonPayload(_ reply: JSONValue) throws -> JSONValue {
            let text = try XCTUnwrap(reply["content"]?.arrayValue?.first?["text"]?.stringValue)
            return try JSONDecoder().decode(JSONValue.self, from: Data(text.utf8))
        }

        // 1. Open page and snapshot.
        let opened = try await run("open_url", [
            "browser": .string("webkit"),
            "url": .string(server.url("/v4").absoluteString),
            "profile": .string(profile),
            "page": .string("main"),
        ])
        XCTAssertNotEqual(opened["isError"]?.boolValue, true)

        let snap = try jsonPayload(try await run("snapshot", ["browser": .string("webkit"), "profile": .string(profile)]))
        let submitId = try XCTUnwrap((snap["elements"]?.arrayValue ?? []).first { $0["label"]?.stringValue == "Submit Order" }?["id"]?.stringValue)

        // 2. Non-mutating assert_not_visible must NOT invalidate `submitId`!
        let absent = try await run("assert_not_visible", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "labelContains": .string("DoesNotExist"),
            "timeout": .double(0),
        ])
        XCTAssertNotEqual(absent["isError"]?.boolValue, true)

        let clickLive = try await run("click", ["elementId": .string(submitId)])
        XCTAssertNotEqual(clickLive["isError"]?.boolValue, true, "assert_not_visible invalidated a live WebKit elementId!")

        // 3. Direct selector-based click, type_text {append: true}, read_text, assert_value WITHOUT prior snapshot!
        let typedAppend = try await run("type_text", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "identifier": .string("note"),
            "text": .string(" World"),
            "append": .bool(true),
        ])
        XCTAssertNotEqual(typedAppend["isError"]?.boolValue, true, "\(typedAppend)")

        let readBack = try jsonPayload(try await run("read_text", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "identifier": .string("note"),
        ]))
        XCTAssertEqual(readBack["text"]?.stringValue, "Hello World")

        let assertVal = try jsonPayload(try await run("assert_value", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "identifier": .string("note"),
            "equals": .string("Hello World"),
            "enabled": .bool(true),
            "timeout": .double(2),
        ]))
        XCTAssertEqual(assertVal["passed"]?.boolValue, true)

        // 4. Unified read_all_text shape `{text, items, count, backend}` (page and elementId).
        let allText = try jsonPayload(try await run("read_all_text", ["browser": .string("webkit"), "profile": .string(profile)]))
        XCTAssertEqual(allText["backend"]?.stringValue, "webkit")
        XCTAssertGreaterThan(allText["count"]?.intValue ?? 0, 0)
        XCTAssertNotNil(allText["items"]?.arrayValue)
        XCTAssertTrue(allText["text"]?.stringValue?.contains("clicked") == true)

        let elAllText = try jsonPayload(try await run("read_all_text", ["elementId": .string(submitId)]))
        XCTAssertEqual(elAllText["backend"]?.stringValue, "webkit")
        XCTAssertEqual(elAllText["count"]?.intValue, 1)
        XCTAssertEqual(elAllText["items"]?.arrayValue?.first?.stringValue, "Submit Order")
        XCTAssertEqual(elAllText["text"]?.stringValue, "Submit Order")

        // 5. Async run_app_code: return statement, top-level await, and rich JS exception extraction.
        let retCode = try jsonPayload(try await run("run_app_code", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "code": .string("const a = 21; return a * 2;"),
            "consent": .bool(true),
        ]))
        XCTAssertEqual(retCode["result"]?.intValue, 42)

        let awaitCode = try jsonPayload(try await run("run_app_code", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "code": .string("const v = await Promise.resolve('async-ok'); return v;"),
        ]))
        XCTAssertEqual(awaitCode["result"]?.stringValue, "async-ok")

        let errCode = try await run("run_app_code", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "code": .string("throw new RangeError('boom-v4')"),
        ])
        XCTAssertEqual(errCode["isError"]?.boolValue, true)
        let errText = errCode["content"]?.arrayValue?.first?["text"]?.stringValue ?? ""
        XCTAssertTrue(errText.contains("RangeError") && errText.contains("boom-v4"), errText)

        // 6. screenshot_window outputPath (file save without base64 bloat).
        let shotFile = FileManager.default.temporaryDirectory.appendingPathComponent("ac-wk-shot-\(UUID().uuidString).jpg")
        defer { try? FileManager.default.removeItem(at: shotFile) }
        let shotReply = try jsonPayload(try await run("screenshot_window", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "outputPath": .string(shotFile.path),
        ]))
        XCTAssertEqual(shotReply["path"]?.stringValue, shotFile.path)
        XCTAssertGreaterThan(shotReply["bytes"]?.intValue ?? 0, 100)
        XCTAssertGreaterThan(shotReply["width"]?.intValue ?? 0, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shotFile.path))

        // 7. list_tabs & close_tab on WebKit + handle eviction.
        let tabs = try jsonPayload(try await run("list_tabs", ["browser": .string("webkit")]))
        XCTAssertEqual(tabs["backend"]?.stringValue, "webkit")
        XCTAssertGreaterThanOrEqual(tabs["count"]?.intValue ?? 0, 1)

        let closed = try jsonPayload(try await run("close_tab", [
            "browser": .string("webkit"),
            "profile": .string(profile),
            "page": .string("main"),
        ]))
        XCTAssertEqual(closed["closed"]?.boolValue, true)
        XCTAssertEqual(closed["count"]?.intValue, 1)

        // Handle from the closed page is synchronously retired before close_tab returns.
        let afterClose = try await run("click", ["elementId": .string(submitId)])
        XCTAssertEqual(afterClose["isError"]?.boolValue, true)
    }
}
