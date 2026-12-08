import CoreJSON
import Foundation
import XCTest
@testable import CLICore

final class CLITests: XCTestCase {

    func testCLIParsePreservesFlagsForPassthroughSubcommands() throws {
        let mcp = try CLICommand.parse(["mcp", "--check"])
        XCTAssertEqual(mcp.command, "mcp")
        XCTAssertEqual(mcp.rest, ["--check"])
        XCTAssertFalse(mcp.showHelp)

        let claudeHelp = try CLICommand.parse(["install-claude", "--help", "--check"])
        XCTAssertEqual(claudeHelp.command, "install-claude")
        XCTAssertEqual(claudeHelp.rest, ["--help", "--check"])
        XCTAssertFalse(claudeHelp.showHelp, "help flag after install-claude must pass through to installer")

        let agy = try CLICommand.parse(["install-antigravity", "--uninstall", "-o", "/tmp/x"])
        XCTAssertEqual(agy.command, "install-antigravity")
        XCTAssertEqual(agy.rest, ["--uninstall", "-o", "/tmp/x"])
        XCTAssertNil(agy.outputPath)
    }

    func testCLIParseExtractsGlobalOptionsForTools() throws {
        let parsed = try CLICommand.parse(["screenshot_window", "app=Safari", "-o", "/tmp/shot.jpg", "--json"])
        XCTAssertEqual(parsed.command, "screenshot_window")
        XCTAssertEqual(parsed.rest, ["app=Safari"])
        XCTAssertEqual(parsed.outputPath, "/tmp/shot.jpg")
        XCTAssertTrue(parsed.rawJSON)
        XCTAssertFalse(parsed.showHelp)

        XCTAssertThrowsError(try CLICommand.parse(["screenshot_window", "-o"])) { err in
            XCTAssertEqual(err as? CLICommand.ParseError, .missingOutputPath)
        }
    }

    func testCLIUniqueTempImagePathNeverCollidesWithinSameMillisecond() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let p1 = CLICommand.uniqueTempImagePath(suffix: "jpg", now: now)
        let p2 = CLICommand.uniqueTempImagePath(suffix: "jpg", now: now)
        XCTAssertNotEqual(p1, p2)
        XCTAssertTrue(p1.hasSuffix(".jpg"))
    }

    func testSuggestionsMatchCaseInsensitivelyAgainstMixedCaseCandidates() {
        let hits = Arguments.suggestions(for: "LIST_WIN", among: ["list_Windows", "Click", "Snapshot"])
        XCTAssertEqual(hits, ["list_Windows"])
    }

    func testLoopbackClientRequestBuildsLoopbackURLAndHeaders() {
        let ep = Endpoint(port: 51234, token: "tok123", pid: 77)
        let req = LoopbackClient.makeRequest(endpoint: ep, body: Data("{}".utf8), clientID: "cli-77", timeout: 60)
        XCTAssertEqual(req.url?.absoluteString, "http://127.0.0.1:51234/mcp")
        XCTAssertEqual(req.httpMethod, "POST")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer tok123")
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-AC-Client"), "cli-77")
        XCTAssertEqual(req.value(forHTTPHeaderField: "Content-Type"), "application/json")
    }
}
