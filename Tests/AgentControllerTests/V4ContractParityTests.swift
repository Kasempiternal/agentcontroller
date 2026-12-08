import XCTest
import CoreJSON
import MCPServer
@testable import MCPTools

/// Enforces 100% schema, annotation, and tool-surface parity between the live Swift
/// `ToolRegistry` and the canonical v4 contract in `contracts/desktop-tools.json`.
final class V4ContractParityTests: XCTestCase {
    private func loadContract() throws -> [String: JSONValue] {
        let testFile = URL(fileURLWithPath: #filePath)
        let repoRoot = testFile
            .deletingLastPathComponent() // AgentControllerTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // repo root
        let contractURL = repoRoot.appendingPathComponent("contracts/desktop-tools.json")
        let data = try Data(contentsOf: contractURL)
        let root = try JSONDecoder().decode(JSONValue.self, from: data)
        let tools = try XCTUnwrap(root["tools"]?.arrayValue, "contracts/desktop-tools.json missing 'tools' array")
        var byName: [String: JSONValue] = [:]
        for tool in tools {
            let name = try XCTUnwrap(tool["name"]?.stringValue)
            byName[name] = tool
        }
        return byName
    }

    func testToolRegistryMatchesDesktopContract100Percent() throws {
        let contract = try loadContract()
        let listed = ToolRegistry().listTools()
        var actual: [String: JSONValue] = [:]
        for tool in listed {
            let name = try XCTUnwrap(tool["name"]?.stringValue)
            XCTAssertNil(actual[name], "duplicate tool registered: \(name)")
            actual[name] = tool
        }

        // Exact tool names (52 tools: no describe_screen, no drag_drop; includes list_tabs, close_tab).
        let expectedNames = Set(contract.keys)
        let actualNames = Set(actual.keys)
        XCTAssertEqual(actualNames.count, 52, "v4 desktop contract specifies exactly 52 tools")
        XCTAssertEqual(actualNames, expectedNames,
                       "missing=\(expectedNames.subtracting(actualNames).sorted()), extra=\(actualNames.subtracting(expectedNames).sorted())")
        XCTAssertFalse(actualNames.contains("describe_screen"))
        XCTAssertFalse(actualNames.contains("drag_drop"))
        XCTAssertTrue(actualNames.contains("list_tabs"))
        XCTAssertTrue(actualNames.contains("close_tab"))

        for name in expectedNames.sorted() {
            let expectedTool = contract[name]!
            let actualTool = actual[name]!

            // 1. Exact annotations.
            let expectedAnn = expectedTool["annotations"]?.objectValue ?? [:]
            let actualAnn = actualTool["annotations"]?.objectValue ?? [:]
            XCTAssertEqual(actualAnn["openWorldHint"]?.boolValue, expectedAnn["openWorldHint"]?.boolValue, "\(name): openWorldHint mismatch")
            XCTAssertEqual(actualAnn["destructiveHint"]?.boolValue, expectedAnn["destructiveHint"]?.boolValue, "\(name): destructiveHint mismatch")
            XCTAssertEqual(actualAnn["readOnlyHint"]?.boolValue ?? false, expectedAnn["readOnlyHint"]?.boolValue ?? false, "\(name): readOnlyHint mismatch")

            // 2. Exact required array.
            let expectedReq = Set(expectedTool["inputSchema"]?["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            let actualReq = Set(actualTool["inputSchema"]?["required"]?.arrayValue?.compactMap(\.stringValue) ?? [])
            XCTAssertEqual(actualReq, expectedReq, "\(name): required fields mismatch")

            // 3. Exact property keys and JSON schema types.
            let expectedProps = expectedTool["inputSchema"]?["properties"]?.objectValue ?? [:]
            let actualProps = actualTool["inputSchema"]?["properties"]?.objectValue ?? [:]
            let expectedPropKeys = Set(expectedProps.keys)
            let actualPropKeys = Set(actualProps.keys)
            XCTAssertEqual(
                actualPropKeys,
                expectedPropKeys,
                "\(name): property keys mismatch: missing=\(expectedPropKeys.subtracting(actualPropKeys).sorted()), extra=\(actualPropKeys.subtracting(expectedPropKeys).sorted())"
            )
            for key in expectedPropKeys.sorted() {
                let expectedType = expectedProps[key]?["type"]?.stringValue
                let actualType = actualProps[key]?["type"]?.stringValue
                XCTAssertEqual(actualType, expectedType, "\(name).\(key): JSON Schema type mismatch")
            }
        }
    }

    func testNavigatingToolsAndBackendSetsAreHonest() {
        XCTAssertEqual(TargetResolver.navigatingTools, [
            "assert_not_visible", "assert_value", "assert_visible",
            "find_elements", "read_all_text", "screenshot_window",
            "snapshot", "wait_for_element",
        ])
        XCTAssertEqual(CapabilityRecord.Backend.webkit.supportedTools, WebKitRouter.supportedTools)
        XCTAssertTrue(CapabilityRecord.Backend.cdp.supportedTools.contains("assert_value"))
        XCTAssertTrue(CapabilityRecord.Backend.cdp.supportedTools.contains("scroll"))
        XCTAssertTrue(CapabilityRecord.Backend.cdp.supportedTools.contains("list_tabs"))
        XCTAssertTrue(CapabilityRecord.Backend.cdp.supportedTools.contains("close_tab"))
        XCTAssertFalse(CapabilityRecord.Backend.cdp.supportedTools.contains("describe_screen"))
        XCTAssertFalse(CapabilityRecord.routableTools.contains("describe_screen"))
        XCTAssertFalse(CapabilityRecord.routableTools.contains("drag_drop"))
    }
}
