import AppKit
import Foundation
import CoreJSON
import MCPServer

/// Browser tab inspection and background-safe tab closing across Safari, attached Chrome CDP,
/// owned headless Chromium CDP, and off-screen WebKit pages.
struct TabTools {
    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "list_tabs",
            description: "List open browser tabs (Safari, attached Chrome CDP, or off-screen WebKit pages) without activating the browser.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "browser": .object([
                        "type": .string("string"),
                        "description": .string("Browser to inspect: 'safari', 'chrome', 'webkit', or 'default'"),
                    ]),
                ]
            )),
            handler: { args in
                try await handleListTabs(args ?? .object([:]))
            }
        ))

        registry.register(.init(
            name: "close_tab",
            description: "Close an open browser tab by tabIndex/windowIndex, urlContains, or WebKit profile/page without stealing focus.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "browser": .object([
                        "type": .string("string"),
                        "description": .string("Browser to act on: 'safari', 'chrome', 'webkit', or 'default'"),
                    ]),
                    "windowIndex": .object([
                        "type": .string("integer"),
                        "description": .string("0-based window index (optional)"),
                    ]),
                    "tabIndex": .object([
                        "type": .string("integer"),
                        "description": .string("0-based tab index within the window"),
                    ]),
                    "urlContains": .object([
                        "type": .string("string"),
                        "description": .string("Close the matching tab whose URL contains this substring"),
                    ]),
                    "profile": .object([
                        "type": .string("string"),
                        "description": .string("WebKit only: profile name of page to close"),
                        "default": .string("default"),
                    ]),
                    "page": .object([
                        "type": .string("string"),
                        "description": .string("WebKit only: page name to close"),
                        "default": .string("main"),
                    ]),
                ]
            )),
            handler: { args in
                try await handleCloseTab(args ?? .object([:]))
            }
        ))
    }

    // MARK: - Resolution & dispatch

    private enum TabBackend {
        case webkit
        case safari(BrowserTarget)
        case cdp(port: UInt16, browserName: String)
    }

    private static func resolveTabBackend(_ args: JSONValue) async throws -> TabBackend {
        let explicit = args["browser"]?.stringValue ?? args["app"]?.stringValue
        let lowered = explicit?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        if lowered == WebKitTarget.name {
            return .webkit
        }
        if lowered == "headless" {
            if let owned = OwnedChromeRegistry.current, owned.isRunning {
                return .cdp(port: owned.port, browserName: "headless")
            }
            throw Refusal(message: "No headless Chromium session is running.")
        }

        // Resolve PID alias to bundle ID when `pid` was provided without `browser`/`app`.
        var browserArg = explicit
        if browserArg == nil, let pidStr = args["pid"]?.stringOrIntValue, let pid = pid_t(pidStr) {
            browserArg = await MainActor.run { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier }
        }

        let target: BrowserTarget
        if let browserArg, !browserArg.isEmpty {
            guard let resolved = BrowserResolver.named(browserArg) else {
                throw Refusal(message: "Browser '\(browserArg)' is not installed or is not a supported browser. Use 'safari', 'chrome', 'webkit', or 'default'.")
            }
            target = resolved
        } else {
            guard let def = BrowserResolver.systemDefault() else {
                throw Refusal(message: "No default web browser found. Pass browser:'safari', 'chrome', or 'webkit'.")
            }
            target = def
        }

        if SafariWindows.isSafariFamily(target.bundleId) {
            return .safari(target)
        }
        if AppCatalog.chromiumCDPBundles.contains(target.bundleId) {
            guard let port = await AttachedChrome.port(for: target) else {
                throw Refusal(message: "\(target.name) has no DevTools debug port open. Relaunch \(target.name) with --remote-debugging-port=9222 to list or close its tabs over CDP.")
            }
            return .cdp(port: port, browserName: target.name)
        }
        throw Refusal(message: "Tab listing/closing is supported on Safari, Chromium browsers with a DevTools debug port, and WebKit (got '\(target.name)').")
    }

    private static func handleListTabs(_ args: JSONValue) async throws -> JSONValue {
        switch try await resolveTabBackend(args) {
        case .webkit:
            return await MainActor.run { WebKitRouter.listTabs() }

        case .safari(let browser):
            let tabs = try await SafariWindows.listTabs(in: browser)
            let items: [JSONValue] = tabs.map { tab in
                .object([
                    "windowIndex": .int(tab.windowIndex),
                    "tabIndex": .int(tab.tabIndex),
                    "title": .string(tab.title),
                    "url": .string(tab.url),
                    "active": .bool(tab.active),
                    "isAgentWindow": .bool(tab.isAgentWindow),
                ])
            }
            return WebPageDriver.formatTabList(backend: "safari", browser: browser.name, tabs: items)

        case .cdp(let port, let browserName):
            let pages = try await WebCDPBackend.shared.listTabs(port: port)
            let items: [JSONValue] = pages.enumerated().map { idx, page in
                .object([
                    "tabIndex": .int(idx),
                    "title": .string(page.title),
                    "url": .string(page.url),
                    "active": .bool(idx == 0),
                ])
            }
            return WebPageDriver.formatTabList(backend: "cdp", browser: browserName, tabs: items)
        }
    }

    private static func handleCloseTab(_ args: JSONValue) async throws -> JSONValue {
        let windowIndex = args["windowIndex"]?.intValue
        let tabIndex = args["tabIndex"]?.intValue
        let urlContains = args["urlContains"]?.stringValue

        switch try await resolveTabBackend(args) {
        case .webkit:
            let target = WebKitTarget.parse(.object((args.objectValue ?? [:]).merging(["browser": .string("webkit")]) { _, new in new })) ?? WebKitTarget()
            return await WebKitRouter.closeTab(arguments: args, target: target)

        case .safari(let browser):
            let outcome = try await SafariWindows.closeTab(
                in: browser,
                windowIndex: windowIndex,
                tabIndex: tabIndex,
                urlContains: urlContains
            )
            return WebPageDriver.formatCloseTab(
                closed: outcome.closed,
                backend: "safari",
                browser: browser.name,
                url: outcome.url
            )

        case .cdp(let port, let browserName):
            let outcome = try await WebCDPBackend.shared.closeTab(
                port: port,
                tabIndex: tabIndex,
                urlContains: urlContains
            )
            return WebPageDriver.formatCloseTab(
                closed: outcome.closed,
                backend: "cdp",
                browser: browserName,
                url: outcome.url
            )
        }
    }
}
