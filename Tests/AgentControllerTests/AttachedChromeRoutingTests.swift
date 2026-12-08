import XCTest
import CoreJSON
import MCPServer
@testable import MCPTools
@testable import AccessibilityEngine

/// A page for a Chrome that publishes a debug port goes in as a background tab over CDP,
/// routed through `TargetResolver` with typed endpoints and zero private dictionary keys.
final class AttachedChromeRoutingTests: XCTestCase {

    override func setUp() {
        super.setUp()
        MainActor.assumeIsolated { BrowserNavigator.refuseLaunchServices = true }
    }

    override func tearDown() {
        AttachedChrome.resolverOverride = nil
        MainActor.assumeIsolated { BrowserNavigator.refuseLaunchServices = false }
        super.tearDown()
    }

    private func attachChrome(port: UInt16 = 9333) throws {
        try XCTSkipUnless(BrowserResolver.named("chrome") != nil, "Google Chrome is not installed")
        AttachedChrome.resolverOverride = { browser in browser.bundleId == "com.google.Chrome" ? port : nil }
    }

    private func cdpEndpoint(
        _ resolution: TargetResolver.Resolution,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> (TargetIdentity, JSONValue)? {
        guard case .cdp(let identity, let args) = resolution else {
            XCTFail("expected .cdp resolution, got \(resolution)", file: file, line: line)
            return nil
        }
        return (identity, args)
    }

    func testASnapshotOfAChromePageGoesToTheDebugPortNotLaunchServices() async throws {
        try attachChrome()
        let before = await MainActor.run { BrowserNavigator.launchServicesOpens }
        let resolved = try await TargetResolver.resolve(
            name: "snapshot",
            arguments: .object(["app": .string("chrome"), "url": .string("https://example.com/keys")])
        )
        let (identity, args) = try XCTUnwrap(cdpEndpoint(resolved))
        XCTAssertEqual(args["url"]?.stringValue, "https://example.com/keys")
        XCTAssertEqual(args["headless"]?.boolValue, false)
        XCTAssertNil(args["app"], "the page is the identity now, not the app")
        XCTAssertNil(args["_cdpPort"], "v4 carries attachedPort on TargetIdentity, never in JSON")
        XCTAssertNil(args["_pageURL"], "v4 carries pageHint on TargetIdentity, never in JSON")
        let after = await MainActor.run { BrowserNavigator.launchServicesOpens }
        XCTAssertEqual(after, before, "the page was handed to LaunchServices")

        XCTAssertEqual(identity.kind, .url)
        XCTAssertEqual(identity.attachedPort, 9333)
        XCTAssertFalse(identity.headless)
    }

    func testEveryNavigatingToolTakesTheSameRoute() async throws {
        try attachChrome()
        XCTAssertEqual(TargetResolver.navigatingTools.count, 8)
        for tool in TargetResolver.navigatingTools {
            let resolved = try await TargetResolver.resolve(
                name: tool,
                arguments: .object(["app": .string("Google Chrome"), "url": .string("https://example.com/")])
            )
            let (identity, _) = try XCTUnwrap(cdpEndpoint(resolved), tool)
            XCTAssertEqual(identity.attachedPort, 9333, tool)
            XCTAssertEqual(identity.kind, .url, tool)
        }
    }

    /// An action naming the page acts on the tab already there via typed pageHint; it never opens one.
    func testAClickNamingAChromePageStaysOnThePageHint() async throws {
        try attachChrome()
        let resolved = try await TargetResolver.resolve(
            name: "click",
            arguments: .object(["app": .string("chrome"), "url": .string("https://example.com/keys"), "labelContains": .string("Save")])
        )
        let (identity, args) = try XCTUnwrap(cdpEndpoint(resolved))
        XCTAssertEqual(identity.kind, .application)
        XCTAssertEqual(identity.raw, "com.google.Chrome")
        XCTAssertEqual(identity.pageHint?.absoluteString, "https://example.com/keys")
        XCTAssertEqual(identity.attachedPort, 9333)
        XCTAssertEqual(args["app"]?.stringValue, "com.google.Chrome")
        XCTAssertNil(args["url"])
    }

    func testOpenURLInChromeBecomesABackgroundTab() async throws {
        try attachChrome()
        let resolved = try await TargetResolver.resolve(
            name: "open_url",
            arguments: .object(["browser": .string("chrome"), "url": .string("https://example.com/")])
        )
        let (identity, args) = try XCTUnwrap(cdpEndpoint(resolved))
        XCTAssertEqual(identity.attachedPort, 9333)
        XCTAssertNil(args["browser"])
    }

    func testOpenURLKeepsItsOwnPathWhenItShouldNotBeABackgroundTab() async throws {
        try attachChrome()
        let nativeCases: [[String: JSONValue]] = [
            ["browser": .string("chrome"), "url": .string("https://example.com/"), "foreground": .bool(true)],
            ["url": .string("myapp://route")],
            ["browser": .string("safari"), "url": .string("https://example.com/")],
        ]
        for arguments in nativeCases {
            let resolved = try await TargetResolver.resolve(name: "open_url", arguments: .object(arguments))
            guard case .native = resolved else {
                return XCTFail("\(arguments) was not kept native: \(resolved)")
            }
        }
        // headless:true with no browser routes to isolated headless CDP (not attached user Chrome).
        let headlessResolved = try await TargetResolver.resolve(
            name: "open_url",
            arguments: .object(["url": .string("https://example.com/"), "headless": .bool(true)])
        )
        let (identity, _) = try XCTUnwrap(cdpEndpoint(headlessResolved))
        XCTAssertTrue(identity.headless)
        XCTAssertNil(identity.attachedPort)
    }

    func testNoDebugPortMeansNativeForOpenURL() async throws {
        try XCTSkipUnless(BrowserResolver.named("chrome") != nil, "Google Chrome is not installed")
        AttachedChrome.resolverOverride = { _ in nil }
        let resolved = try await TargetResolver.resolve(
            name: "open_url",
            arguments: .object(["browser": .string("chrome"), "url": .string("https://example.com/")])
        )
        guard case .native = resolved else {
            return XCTFail("routed to CDP without a debug port: \(resolved)")
        }
    }

    /// Forged `_cdpPort` / `_pageURL` keys sent by an untrusted client have zero effect in v4.
    func testClientSentUnderscoreKeysAreIgnored() {
        let sent: JSONValue = .object([
            "url": .string("https://example.com/"),
            "_cdpPort": .int(1234),
            "_pageURL": .string("https://example.com/other"),
        ])
        let identity = BackendRouter.identity(from: sent)
        XCTAssertNil(identity?.attachedPort)
        XCTAssertNil(identity?.pageHint)
    }

    func testThePortMustBelongToTheNamedBrowsersBundle() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ac-bundles-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        func bundle(_ relative: String, id: String) throws -> String {
            let contents = root.appendingPathComponent(relative).appendingPathComponent("Contents")
            try FileManager.default.createDirectory(at: contents.appendingPathComponent("MacOS"), withIntermediateDirectories: true)
            try (["CFBundleIdentifier": id] as NSDictionary).write(to: contents.appendingPathComponent("Info.plist"))
            return contents.appendingPathComponent("MacOS/Browser").path
        }
        let clone = try bundle("com.google.Chrome.code_sign_clone/code_sign_clone.Ab12/Google Chrome.app.bundle", id: "com.google.Chrome")
        let edge = try bundle("Microsoft Edge.app", id: "com.microsoft.edgemac")
        XCTAssertEqual(AttachedChrome.bundleIdentifier(ofExecutable: clone), "com.google.Chrome")
        XCTAssertEqual(AttachedChrome.bundleIdentifier(ofExecutable: edge), "com.microsoft.edgemac")
        XCTAssertNil(AttachedChrome.bundleIdentifier(ofExecutable: "/usr/bin/python3"))
    }

    func testSafariReusesOnlyTheSameDocument() throws {
        let page = try XCTUnwrap(URL(string: "https://dash.example.com/keys?team=1"))
        XCTAssertTrue(BrowserNavigator.sameDocument("https://dash.example.com/keys?team=1", page))
        XCTAssertTrue(BrowserNavigator.sameDocument("https://DASH.example.com/keys/?team=1#new", page))
        XCTAssertFalse(BrowserNavigator.sameDocument("https://dash.example.com/keys/add?team=1", page), "a page under the path is another page")
        XCTAssertFalse(BrowserNavigator.sameDocument("https://dash.example.com/keys?team=2", page))
        XCTAssertFalse(BrowserNavigator.sameDocument("http://dash.example.com/keys?team=1", page))
        XCTAssertFalse(BrowserNavigator.sameDocument(nil, page))
        let root = try XCTUnwrap(URL(string: "https://example.com"))
        XCTAssertTrue(BrowserNavigator.sameDocument("https://example.com/", root))
        XCTAssertFalse(BrowserNavigator.sameDocument("https://example.com/inbox", root), "the site root is not every page on it")
    }

    func testAHandOffActivationIsUndoneAndAttributedToTheServer() {
        XCTAssertTrue(FocusWatcher.isStolenFocus(
            activatedPID: 42, drivenPIDs: [], expected: false, guardEnabled: true,
            secondsSinceLastDispatch: 0.2, secondsSinceUserInput: 0.1, handedOff: true, handOffOverridesInput: true),
            "Chrome jumped forward while the user typed")
        XCTAssertFalse(FocusWatcher.isStolenFocus(
            activatedPID: 42, drivenPIDs: [42], expected: false, guardEnabled: true,
            secondsSinceLastDispatch: 0.2, secondsSinceUserInput: 0.1, handedOff: true, handOffOverridesInput: false),
            "the user clicked Safari to look at the page")
        XCTAssertTrue(FocusWatcher.isStolenFocus(
            activatedPID: 42, drivenPIDs: [], expected: false, guardEnabled: true,
            secondsSinceLastDispatch: 0.2, secondsSinceUserInput: 10, handedOff: true, handOffOverridesInput: false),
            "Safari came forward by itself after the hand-off")
        XCTAssertFalse(FocusWatcher.isStolenFocus(
            activatedPID: 42, drivenPIDs: [], expected: false, guardEnabled: false,
            secondsSinceLastDispatch: 0.2, handedOff: true, handOffOverridesInput: true), "Focus Guard off")
        XCTAssertFalse(FocusWatcher.isStolenFocus(
            activatedPID: 42, drivenPIDs: [], expected: true, guardEnabled: true,
            secondsSinceLastDispatch: 0.2, handedOff: true, handOffOverridesInput: true), "foreground:true asked for it")
        let message = FocusWatcher.handoffMessage(appName: "Google Chrome")
        XCTAssertTrue(message.contains("this server handed it a page"))
        XCTAssertFalse(message.contains("outside this server"))
    }
}
