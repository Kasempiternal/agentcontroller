import Foundation
import CoreJSON

/// What the agent named as the thing to drive. One identity covering bundle ID, app name,
/// PID (from `pid` or `app`), URL, or iOS simulator UDID.
public struct TargetIdentity: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case url
        case iosSimulator
        case processID
        case application
    }

    public let raw: String
    public let kind: Kind
    public let url: URL?
    public let pid: pid_t?
    public let bundleHint: String?
    public let udid: String?
    /// The page a browser identity is meant to be on, carried in Swift types instead of
    /// hidden argument keys. Selects a tab, never navigates.
    public private(set) var pageHint: URL?
    /// Explicit `headless:true`: route to the isolated headless Chromium.
    public private(set) var headless = false
    /// DevTools port of the user's own verified browser (`AttachedChrome`).
    public private(set) var attachedPort: UInt16?

    public init(raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        self.raw = trimmed
        if let parsed = Self.parseURL(trimmed) {
            self.kind = .url
            self.url = parsed
            self.pid = nil
            self.bundleHint = nil
            self.udid = nil
        } else if let udid = Self.parseUDID(trimmed) {
            self.kind = .iosSimulator
            self.url = nil
            self.pid = nil
            self.bundleHint = nil
            self.udid = udid
        } else if let pid = Self.parsePID(trimmed) {
            self.kind = .processID
            self.url = nil
            self.pid = pid
            self.bundleHint = nil
            self.udid = nil
        } else {
            self.kind = .application
            self.url = nil
            self.pid = nil
            self.bundleHint = trimmed
            self.udid = nil
        }
    }

    /// Pull an identity out of a tool-arguments object. Accepts `udid`, `app`, `target`,
    /// `bundleId`, `pid` (integer or string alias for `app`), `browser`, and `url`.
    /// Explicit `app`/`pid` ALWAYS beats `url`.
    public static func from(arguments: JSONValue?) -> TargetIdentity? {
        if let udid = arguments?["udid"]?.stringValue, parseUDID(udid) != nil || isHardwareUDID(udid) {
            return TargetIdentity(raw: udid)
        }
        for key in ["app", "target", "bundleId"] {
            if let value = arguments?[key]?.stringOrIntValue, !value.isEmpty {
                if let (browser, _) = splitBrowserPrefix(value) {
                    return TargetIdentity(raw: browser)
                }
                return TargetIdentity(raw: value)
            }
        }
        if let pidVal = arguments?["pid"]?.stringOrIntValue, !pidVal.isEmpty {
            return TargetIdentity(raw: pidVal)
        }
        if let browser = arguments?["browser"]?.stringValue, !browser.isEmpty {
            let lowered = browser.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if lowered != "headless" && lowered != "default" && lowered != "system" {
                return TargetIdentity(raw: browser)
            }
        }
        if let url = arguments?["url"]?.stringValue, parseURL(url) != nil {
            return TargetIdentity(raw: url)
        }
        return nil
    }

    public func routed(pageHint: URL?, headless: Bool, attachedPort: UInt16? = nil) -> TargetIdentity {
        var copy = self
        copy.pageHint = pageHint
        copy.headless = headless
        copy.attachedPort = attachedPort
        return copy
    }

    public static func pageURL(arguments: JSONValue?) -> URL? {
        for key in ["app", "target"] {
            if let value = arguments?[key]?.stringValue, let (_, url) = splitBrowserPrefix(value) {
                return url
            }
        }
        if let raw = arguments?["url"]?.stringValue { return parseURL(raw) }
        return nil
    }

    static func splitBrowserPrefix(_ raw: String) -> (String, URL)? {
        let prefixes = ["safari:": "com.apple.Safari", "chrome:": "com.google.Chrome"]
        for (prefix, bundle) in prefixes where raw.lowercased().hasPrefix(prefix) {
            if let url = parseURL(String(raw.dropFirst(prefix.count))) { return (bundle, url) }
        }
        return nil
    }

    public var isHTTP: Bool {
        guard let url else { return false }
        let scheme = url.scheme?.lowercased() ?? ""
        return scheme == "http" || scheme == "https" || scheme == "file" || scheme == "about" || scheme == "data"
    }

    public static func parseURL(_ raw: String) -> URL? {
        let lowered = raw.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://")
            || lowered.hasPrefix("file://") || lowered.hasPrefix("about:")
            || lowered.hasPrefix("data:") {
            return URL(string: raw)
        }
        return nil
    }

    public static func isHardwareUDID(_ raw: String) -> Bool {
        let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 8, parts[1].count == 16 else { return false }
        return parts.allSatisfy { $0.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) } }
    }

    public static func hardwareDeviceGuidance(_ udid: String) -> String {
        "'\(udid)' is a physical iPhone/iPad. The macOS server drives simulators and Mac apps; physical devices go through the iOS server: "
            + "mcp__agentcontroller-ios__scan_ui / tap_element / device_action(s) / get_screenshot with udid:\"\(udid)\". "
            + "If that server is not connected, build it (`cd <agentcontroller>/iOS && npm ci && npm run build`, or run `agentcontroller install-claude` / `Integrations/claude/install.sh`) "
            + "and restart the session; do not ask the user to drive the phone."
    }

    public static func parseUDID(_ raw: String) -> String? {
        let value = raw.hasPrefix("sim:") ? String(raw.dropFirst(4)) : raw
        if value.lowercased() == "booted" { return "booted" }
        let compact = value.replacingOccurrences(of: "-", with: "")
        let hex = compact.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "0123456789abcdefABCDEF").contains($0) }
        if hex && (compact.count == 40 || compact.count == 32) { return value }
        return nil
    }

    public static func parsePID(_ raw: String) -> pid_t? {
        guard !raw.isEmpty, raw.allSatisfy({ $0.isNumber }), let value = Int32(raw), value > 0 else {
            return nil
        }
        return pid_t(value)
    }
}

public enum AppCatalog: Equatable, Sendable {
    /// All supported desktop browser bundle identifiers (Chromium, Firefox, and Safari families).
    public static let browserBundles: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "org.chromium.Chromium",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "company.thebrowser.Browser",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
        "org.mozilla.firefox",
        "org.mozilla.nightly",
        "com.apple.Safari",
        "com.apple.SafariTechnologyPreview",
    ]

    public static let chromiumCDPBundles: Set<String> = [
        "com.google.Chrome",
        "com.google.Chrome.canary",
        "com.google.Chrome.beta",
        "com.google.Chrome.dev",
        "org.chromium.Chromium",
        "com.brave.Browser",
        "com.microsoft.edgemac",
        "company.thebrowser.Browser",
        "com.operasoftware.Opera",
        "com.vivaldi.Vivaldi",
    ]

    public static let blenderBundles: Set<String> = [
        "org.blenderfoundation.blender",
    ]

    public static let blenderNames: Set<String> = [
        "blender", "blender.app",
    ]

    public static let browserNames: Set<String> = [
        "google chrome", "chrome", "chromium", "brave", "microsoft edge", "edge",
        "safari", "firefox", "opera", "vivaldi", "arc",
    ]

    public static func isChromium(_ identity: TargetIdentity) -> Bool {
        if identity.kind == .url { return identity.isHTTP }
        let key = identity.bundleHint?.lowercased() ?? ""
        if chromiumCDPBundles.contains(identity.bundleHint ?? "") { return true }
        if chromiumCDPBundles.contains(where: { $0.lowercased() == key }) { return true }
        return ["google chrome", "chrome", "chromium", "brave", "microsoft edge",
                "edge", "opera", "vivaldi", "arc"].contains(key)
    }

    public static func isBrowser(_ identity: TargetIdentity) -> Bool {
        if identity.kind == .url { return identity.isHTTP }
        let hint = identity.bundleHint ?? ""
        if browserBundles.contains(hint) { return true }
        return browserNames.contains(hint.lowercased())
    }

    public static func isBlender(_ identity: TargetIdentity) -> Bool {
        let hint = identity.bundleHint ?? ""
        if blenderBundles.contains(hint) { return true }
        return blenderNames.contains(hint.lowercased())
    }

    public static func isSafari(_ identity: TargetIdentity) -> Bool {
        let hint = identity.bundleHint ?? ""
        return hint == "com.apple.Safari" || hint == "com.apple.SafariTechnologyPreview"
            || hint.lowercased() == "safari" || hint.lowercased() == "safari technology preview"
    }
}
