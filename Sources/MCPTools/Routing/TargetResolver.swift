import Foundation
import CoreJSON
import MCPServer

/// Resolves each tool call once into a typed `Resolution` before any backend runs.
enum TargetResolver {
    /// Canonical v4 set of 8 navigating tools shared identically across WebKit, CDP, and Safari/AX.
    /// Passing `url` to any of these navigates to that page before running the tool.
    static let navigatingTools: Set<String> = [
        "assert_not_visible",
        "assert_value",
        "assert_visible",
        "find_elements",
        "read_all_text",
        "screenshot_window",
        "snapshot",
        "wait_for_element",
    ]

    enum Resolution: Sendable {
        /// A live handle owned by a non-AX backend (WebKit, CDP, Blender, iOS Simulator).
        case routedHandle(ref: RoutedRef)
        /// A retired/evicted non-AX handle; fails immediately with a consistent stale message.
        case staleHandle(message: String)
        /// An explicit `browser:"webkit"` / `app:"webkit"` call.
        case webkit(target: WebKitTarget)
        /// A direct CDP endpoint (attached user Chrome or isolated headless Chromium).
        case cdp(identity: TargetIdentity, arguments: JSONValue)
        /// A native app, Safari/AX browser, Blender/iOS/attached-Chrome probe target, or tab tool.
        case native(arguments: JSONValue, pageHint: URL?, notice: String?)
        /// Resolution failed upfront (e.g. non-installed browser, Safari holdOff, hardware UDID).
        case failed(JSONValue)
    }

    static func resolve(name: String, arguments: JSONValue) async throws -> Resolution {
        // 1. Live or retired non-AX element handle takes precedence over any browser lookup.
        if let handleId = arguments["elementId"]?.stringValue {
            if let ref = await HandleRegistry.shared.resolve(handleId) {
                return .routedHandle(ref: ref)
            }
            if await HandleRegistry.shared.isRetiredRouted(handleId) {
                return .staleHandle(message: WebPageDriver.staleHandleMessage(handleId))
            }
        }

        // 2. Explicit WebKit target (`browser:"webkit"` / `app:"webkit"` / `target:"webkit"`).
        if let webkit = WebKitTarget.parse(arguments) {
            return .webkit(target: webkit)
        }

        // 3. Browser tab tools dispatch directly inside TabTools (Safari / CDP / WebKit).
        if name == "list_tabs" || name == "close_tab" {
            return .native(arguments: arguments, pageHint: nil, notice: nil)
        }

        // 4. `open_url`: route to attached Chrome CDP (background tab) or headless Chromium when requested.
        if name == "open_url" {
            return await resolveOpenURL(arguments)
        }

        // 5. Calls carrying a page URL (url arg or URL-shaped app/target).
        guard let page = TargetIdentity.pageURL(arguments: arguments) else {
            // Fail closed if the caller named an unrecognized browser even without a URL.
            if let rawBrowser = arguments["browser"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
               !rawBrowser.isEmpty {
                let lowered = rawBrowser.lowercased()
                if lowered != "headless", lowered != "default", lowered != "system",
                   BrowserResolver.named(rawBrowser) == nil {
                    return .failed(ToolResult.error(
                        "Browser '\(rawBrowser)' is not installed. Default browser: \(BrowserResolver.systemDefault()?.name ?? "unknown"). Not falling back to another browser."
                    ))
                }
            }
            return .native(arguments: arguments, pageHint: nil, notice: nil)
        }

        let appArg = arguments["app"]?.stringValue ?? arguments["target"]?.stringValue
        let explicitBrowser = arguments["browser"]?.stringValue
        // Non-browser native app (e.g. an Electron app with an unrelated `url` field) stays native.
        if let appArg,
           TargetIdentity.splitBrowserPrefix(appArg) == nil,
           TargetIdentity.parseURL(appArg) == nil,
           !BrowserResolver.isBrowserName(appArg),
           explicitBrowser == nil {
            return .native(arguments: arguments, pageHint: nil, notice: nil)
        }

        let browserAppArg = appArg.flatMap { TargetIdentity.splitBrowserPrefix($0)?.0 }
            ?? appArg.flatMap { BrowserResolver.isBrowserName($0) ? $0 : nil }

        let choice: BrowserChoice
        do {
            choice = try BrowserResolver.choose(
                browser: explicitBrowser,
                app: browserAppArg,
                headless: arguments["headless"]?.boolValue
            )
        } catch {
            return .failed(ToolResult.error(error.localizedDescription))
        }

        switch choice {
        case .headless:
            let identity = TargetIdentity(raw: page.absoluteString)
                .routed(pageHint: nil, headless: true, attachedPort: nil)
            return .cdp(identity: identity, arguments: headlessArguments(arguments, page: page))

        case .browser(let browser):
            if let port = await AttachedChrome.port(for: browser) {
                if navigatingTools.contains(name) {
                    let identity = TargetIdentity(raw: page.absoluteString)
                        .routed(pageHint: nil, headless: false, attachedPort: port)
                    return .cdp(identity: identity, arguments: attachedArguments(arguments, page: page))
                } else {
                    let identity = TargetIdentity(raw: browser.bundleId)
                        .routed(pageHint: page, headless: false, attachedPort: port)
                    return .cdp(identity: identity, arguments: browserArguments(arguments, browser: browser))
                }
            }

            let args = browserArguments(arguments, browser: browser)
            guard navigatingTools.contains(name) else {
                return .native(arguments: args, pageHint: page, notice: nil)
            }
            do {
                let outcome = try await BrowserNavigator.navigate(page, in: browser)
                return .native(
                    arguments: args,
                    pageHint: page,
                    notice: navigationNotice(page: page, browser: browser.name, outcome: outcome)
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return .failed(ToolResult.error(error.localizedDescription))
            }
        }
    }

    private static func resolveOpenURL(_ arguments: JSONValue) async -> Resolution {
        guard let raw = arguments["url"]?.stringValue,
              let page = URL(string: raw),
              let scheme = page.scheme?.lowercased() else {
            return .native(arguments: arguments, pageHint: nil, notice: nil)
        }
        let explicitBrowser = arguments["browser"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicitLower = explicitBrowser?.lowercased()
        let browserApp = arguments["app"]?.stringValue.flatMap { BrowserResolver.isBrowserName($0) ? $0 : nil }
        let wantsHeadless = explicitLower == "headless"
            || (explicitBrowser == nil && browserApp == nil && arguments["headless"]?.boolValue == true)
        let isHTTP = scheme == "http" || scheme == "https"

        if wantsHeadless {
            guard isHTTP else {
                return .failed(ToolResult.error("Headless Chromium only opens http(s) URLs; refusing to open '\(scheme):' URL."))
            }
            let identity = TargetIdentity(raw: page.absoluteString)
                .routed(pageHint: nil, headless: true, attachedPort: nil)
            return .cdp(identity: identity, arguments: headlessArguments(arguments, page: page))
        }
        guard isHTTP else {
            return .native(arguments: arguments, pageHint: nil, notice: nil)
        }
        guard arguments["foreground"]?.boolValue != true else {
            return .native(arguments: arguments, pageHint: nil, notice: nil)
        }
        let named = (explicitBrowser?.isEmpty == false ? explicitBrowser : nil) ?? browserApp
        guard let browser = named.map(BrowserResolver.named) ?? BrowserResolver.systemDefault(),
              let port = await AttachedChrome.port(for: browser) else {
            return .native(arguments: arguments, pageHint: nil, notice: nil)
        }
        let identity = TargetIdentity(raw: page.absoluteString)
            .routed(pageHint: nil, headless: false, attachedPort: port)
        return .cdp(identity: identity, arguments: attachedArguments(arguments, page: page))
    }

    // MARK: - Clean argument projection (zero private keys)

    static func attachedArguments(_ arguments: JSONValue, page: URL) -> JSONValue {
        var args = arguments.objectValue ?? [:]
        args.removeValue(forKey: "app")
        args.removeValue(forKey: "target")
        args.removeValue(forKey: "browser")
        args["url"] = .string(page.absoluteString)
        args["headless"] = .bool(false)
        return .object(args)
    }

    static func headlessArguments(_ arguments: JSONValue, page: URL) -> JSONValue {
        var args = arguments.objectValue ?? [:]
        args.removeValue(forKey: "app")
        args.removeValue(forKey: "target")
        args.removeValue(forKey: "browser")
        args["url"] = .string(page.absoluteString)
        args["headless"] = .bool(true)
        return .object(args)
    }

    static func browserArguments(_ arguments: JSONValue, browser: BrowserTarget) -> JSONValue {
        var args = arguments.objectValue ?? [:]
        args["app"] = .string(browser.bundleId)
        args.removeValue(forKey: "target")
        args.removeValue(forKey: "url")
        args.removeValue(forKey: "browser")
        return .object(args)
    }

    // MARK: - Notices

    static func navigationNotice(page: URL, browser: String, outcome: BrowserNavigator.Outcome) -> String {
        let notice = pageNotice(page: page, browser: browser, outcome: outcome)
        return outcome.fallbackNote.map { notice + " " + $0 } ?? notice
    }

    private static func pageNotice(page: URL, browser: String, outcome: BrowserNavigator.Outcome) -> String {
        if let agent = outcome.agentWindow {
            let state = outcome.loaded
                ? "loaded in \(outcome.waitedMs)ms"
                : "NOT confirmed loaded after \(outcome.waitedMs)ms (page reports \(outcome.pageURL ?? "no URL")); re-snapshot if content looks stale"
            return SafariWindowPolicy.freshNotice(page: page, browser: browser, id: agent.id, because: agent.because, created: agent.created)
                + " (\(state))."
        }
        if outcome.reused {
            let notice = "\(page.absoluteString) is already the front tab in \(browser); used as it is, no new tab."
            return outcome.wasFrontmost ? notice + " " + frontmostNotice(browser: browser) : notice
        }
        let state = outcome.loaded
            ? "loaded in \(outcome.waitedMs)ms"
            : "NOT confirmed loaded after \(outcome.waitedMs)ms (page reports \(outcome.pageURL ?? "no URL")); re-snapshot if content looks stale"
        var notice = "Opened \(page.absoluteString) in \(browser) (background, \(state))."
        if outcome.wasFrontmost { notice += " " + frontmostNotice(browser: browser) }
        return notice
    }

    static func frontmostNotice(browser: String) -> String {
        "\(browser) was frontmost; the new tab is in the user's view. Prefer driving it only while the user isn't using it."
    }
}
