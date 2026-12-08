import ApplicationServices
import Foundation
import AccessibilityEngine
import CoreJSON

/// Canonical JSON Schema fragments matching `contracts/desktop-tools.json`.
/// Composing tool schemas from these builders guarantees zero key/type/default drift
/// across the 52 desktop tools.
enum ToolSchemas {
    static func object(
        _ properties: [String: JSONValue],
        required: [String] = []
    ) -> JSONValue {
        .object([
            "type": .string("object"),
            "properties": .object(properties),
            "required": .array(required.map { .string($0) }),
        ])
    }

    static func merging(_ parts: [String: JSONValue]...) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        for part in parts {
            for (k, v) in part { out[k] = v }
        }
        return out
    }

    static let appAndPID: [String: JSONValue] = [
        "app": .object([
            "type": .string("string"),
            "description": .string("Target bundle ID, app name, PID string, URL, or simulator UDID"),
        ]),
        "pid": .object([
            "type": .string("integer"),
            "description": .string("Numeric process ID alias for app"),
        ]),
    ]

    static let webBrowser: [String: JSONValue] = [
        "url": .object([
            "type": .string("string"),
            "description": .string("Web page URL (routes to browser/CDP/WebKit)"),
        ]),
        "browser": .object([
            "type": .string("string"),
            "description": .string("Browser target: 'webkit', 'safari', 'chrome', 'firefox', 'edge', 'brave', 'arc', bundle ID, or 'default'"),
        ]),
        "headless": .object([
            "type": .string("boolean"),
            "description": .string("When true with a URL, run in an isolated headless Chromium instead of the user's browser"),
            "default": .bool(false),
        ]),
    ]

    static let webKitOptions: [String: JSONValue] = [
        "profile": .object([
            "type": .string("string"),
            "description": .string("WebKit only: persistent cookie/storage profile name"),
            "default": .string("default"),
        ]),
        "page": .object([
            "type": .string("string"),
            "description": .string("WebKit only: named page within the profile"),
            "default": .string("main"),
        ]),
        "width": .object([
            "type": .string("number"),
            "description": .string("WebKit only: viewport width in CSS pixels (1-8000)"),
        ]),
        "height": .object([
            "type": .string("number"),
            "description": .string("WebKit only: viewport height in CSS pixels (1-8000)"),
        ]),
        "colorScheme": .object([
            "type": .string("string"),
            "description": .string("WebKit only: prefers-color-scheme"),
            "enum": .array([.string("light"), .string("dark"), .string("system")]),
            "default": .string("light"),
        ]),
        "deviceScaleFactor": .object([
            "type": .string("number"),
            "description": .string("WebKit only: device pixel ratio (0.5-5)"),
            "default": .int(2),
        ]),
        "allowFile": .object([
            "type": .string("boolean"),
            "description": .string("WebKit only: allow loading file: or data: URLs for this call"),
            "default": .bool(false),
        ]),
        "settleMs": .object([
            "type": .string("number"),
            "description": .string("WebKit only: extra milliseconds to wait after load"),
            "default": .int(300),
        ]),
        "reload": .object([
            "type": .string("boolean"),
            "description": .string("WebKit only: force reload even when already on the URL"),
            "default": .bool(false),
        ]),
    ]

    static let elementIdProperty: [String: JSONValue] = [
        "elementId": .object([
            "type": .string("string"),
            "description": .string("Element handle ID (e.g. 'e7') from snapshot; auto-resolves target app when omitted"),
        ]),
    ]

    static let foregroundProperty: [String: JSONValue] = [
        "foreground": .object([
            "type": .string("boolean"),
            "description": .string("When true, allow activating the app and using global HID input (refused while Focus Guard is on)"),
            "default": .bool(false),
        ]),
    ]

    static let captureEncoding: [String: JSONValue] = [
        "format": .object([
            "type": .string("string"),
            "enum": .array([.string("jpeg"), .string("png")]),
            "default": .string("jpeg"),
            "description": .string("Image format ('jpeg' default, or 'png')"),
        ]),
        "maxLongestSide": .object([
            "type": .string("integer"),
            "default": .int(1280),
            "description": .string("Maximum longest image side in pixels (default 1280)"),
        ]),
        "quality": .object([
            "type": .string("number"),
            "default": .double(0.75),
            "description": .string("JPEG quality 0-1 (default 0.75; ignored for PNG)"),
        ]),
        "outputPath": .object([
            "type": .string("string"),
            "description": .string("Write image directly to this file path and return {path, width, height, bytes, format} without inline base64"),
        ]),
    ]

    static let coordinates: [String: JSONValue] = [
        "x": .object([
            "type": .string("number"),
            "description": .string("X coordinate (screen points for AX, viewport CSS pixels for WebKit/CDP)"),
        ]),
        "y": .object([
            "type": .string("number"),
            "description": .string("Y coordinate (screen points for AX, viewport CSS pixels for WebKit/CDP)"),
        ]),
    ]
}

extension AXElement {
    /// Walk the parent chain up to the enclosing `AXWindow`. Bounded to 64 hops.
    func enclosingWindow() -> AXElement? {
        var current: AXElement? = self
        var hops = 0
        while let node = current, hops < 64 {
            if node.role == "AXWindow" { return node }
            current = node.parent
            hops += 1
        }
        return nil
    }
}
