import AppKit
import Foundation
import ImageIO
import AccessibilityEngine
import CoreJSON
import MCPServer
import ScreenCapture

/// `browser:"webkit"` (or `app:"webkit"`): the page is WebKit rendered off screen inside this app.
struct WebKitTarget: Equatable, Sendable {
    var profile = "default"
    var page = "main"
    var url: URL?
    var options = WebKitBackend.Options()
    /// An argument the call got wrong, reported before any page is touched.
    var problem: String?
    /// `allowFile:true`: the caller may start a file: or data: URL (a web page never can).
    var allowFile = false

    var key: String { WebKitBackend.key(profile: profile, name: page) }

    static let name = "webkit"

    /// Canonical WebKit option schema properties matching `contracts/desktop-tools.json`.
    static var optionSchema: [String: JSONValue] { ToolSchemas.webKitOptions }

    /// nil when the call does not name WebKit.
    static func parse(_ arguments: JSONValue) -> WebKitTarget? {
        var target = WebKitTarget()
        var named = false
        for key in ["browser", "app", "target"] {
            guard let value = arguments[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { continue }
            if value == name {
                named = true
            } else if value.hasPrefix(name + ":") {
                named = true
                target.url = TargetIdentity.parseURL(String(value.dropFirst(name.count + 1)))
            }
        }
        guard named else { return nil }
        if target.url == nil, let raw = arguments["url"]?.stringValue {
            target.url = TargetIdentity.parseURL(raw)
            if target.url == nil, !raw.isEmpty {
                target.problem = "url must be an http(s) URL or about:blank (file: and data: need allowFile:true): \(raw)"
            }
        }
        target.allowFile = arguments["allowFile"]?.boolValue == true
        if target.problem == nil, let url = target.url,
           let refusal = WebKitURLPolicy.refusal(forAgentLoad: url, allowFile: target.allowFile) {
            target.problem = refusal
        }
        if let profile = arguments["profile"]?.stringValue, !profile.isEmpty { target.profile = sanitized(profile) }
        if let page = arguments["page"]?.stringValue, !page.isEmpty { target.page = sanitized(page) }
        target.options.width = dimension(arguments["width"], "width", &target.problem)
        target.options.height = dimension(arguments["height"], "height", &target.problem)
        if let scheme = arguments["colorScheme"]?.stringValue {
            if let parsed = WebKitBackend.ColorScheme(rawValue: scheme.lowercased()) {
                target.options.colorScheme = parsed
            } else {
                target.problem = "colorScheme must be light, dark or system, got \(scheme)"
            }
        }
        if let factor = (arguments["deviceScaleFactor"] ?? arguments["dpr"])?.doubleValue {
            if factor >= 0.5, factor <= 5 {
                target.options.scale = CGFloat(factor)
            } else {
                target.problem = "deviceScaleFactor must be between 0.5 and 5, got \(factor)"
            }
        }
        return target
    }

    private static func dimension(_ value: JSONValue?, _ name: String, _ problem: inout String?) -> CGFloat? {
        guard let value, let number = value.doubleValue else { return nil }
        guard number >= 1, number <= Double(WebKitBackend.maxViewportSide) else {
            problem = "\(name) must be between 1 and \(Int(WebKitBackend.maxViewportSide)) CSS pixels, got \(number)"
            return nil
        }
        return CGFloat(number)
    }

    /// Names become part of a key and a store identifier, never a path.
    private static func sanitized(_ raw: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        let cleaned = String(raw.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" }.prefix(48))
        return cleaned.isEmpty ? "default" : cleaned
    }
}

enum WebKitRouter {
    /// What the WebKit backend implements (matches `contracts/desktop-tools.json`).
    static let supportedTools: Set<String> = [
        "open_url", "snapshot", "read_text", "read_all_text",
        "click", "double_click", "type_text", "send_shortcut", "scroll",
        "find_elements", "assert_visible", "assert_not_visible", "assert_value", "wait_for_element",
        "screenshot_window", "screenshot_element", "set_window_bounds", "get_window_bounds",
        "run_app_code", "list_tabs", "close_tab",
    ]

    /// Subset of `supportedTools` that advertise the full 9 WebKit viewport/profile options.
    static let optionAdvertisedTools: Set<String> = supportedTools.subtracting(["list_tabs", "close_tab"])

    /// Entry for a call that names WebKit (`app`, `browser`, `target`).
    static func handle(name: String, arguments: JSONValue, target: WebKitTarget) async -> JSONValue {
        if let problem = target.problem { return ToolResult.error(problem) }
        guard supportedTools.contains(name) else {
            return ToolResult.error(CapabilityRecord.unsupportedMessage(tool: name, backend: .webkit))
        }
        do {
            return try await run(name: name, arguments: arguments, target: target)
        } catch {
            return ToolResult.error(error.localizedDescription)
        }
    }

    /// Entry for a call that carries a live WebKit `elementId`.
    static func handle(name: String, arguments: JSONValue, ref: RoutedRef) async -> JSONValue {
        guard case .webkit(let key, _, _, _, _) = ref else { return ToolResult.error("Not a WebKit element") }
        guard supportedTools.contains(name) else {
            return ToolResult.error(CapabilityRecord.unsupportedMessage(tool: name, backend: .webkit))
        }
        var target = WebKitTarget()
        let parts = key.split(separator: "/", maxSplits: 1).map(String.init)
        if parts.count == 2 { target.profile = parts[0]; target.page = parts[1] }
        do {
            return try await run(name: name, arguments: arguments, target: target, resolvedRef: ref)
        } catch {
            return ToolResult.error(error.localizedDescription)
        }
    }

    @MainActor
    private static func run(
        name: String,
        arguments: JSONValue,
        target: WebKitTarget,
        resolvedRef: RoutedRef? = nil
    ) async throws -> JSONValue {
        let backend = WebKitBackend.shared

        if name == "list_tabs" {
            return listTabs(backend: backend)
        }
        if name == "close_tab" {
            return await closeTab(backend: backend, arguments: arguments, target: target)
        }

        if let ref = resolvedRef {
            return try await perform(name: name, arguments: arguments, ref: ref)
        }
        if let handle = arguments["elementId"]?.stringValue {
            guard let ref = await HandleRegistry.shared.resolve(handle), case .webkit = ref else {
                throw WebKitBackend.Failure(message: WebPageDriver.staleHandleMessage(handle))
            }
            return try await perform(name: name, arguments: arguments, ref: ref)
        }

        let navigates = name == "open_url" || TargetResolver.navigatingTools.contains(name)
        let page: WebKitPage
        if let existing = backend.page(key: target.key) {
            page = existing
            existing.touch()
            if existing.apply(target.options) { await existing.settle() }
        } else if target.url != nil || name == "open_url" {
            page = backend.page(profile: target.profile, name: target.page, options: target.options)
        } else {
            throw WebKitBackend.Failure.noPage(target.key)
        }

        var note: String?
        if navigates, let url = target.url {
            let reload = arguments["reload"]?.boolValue == true
            if reload || !page.isShowing(url) {
                let outcome = reload ? await page.reload() : await page.load(url, allowFile: target.allowFile)
                if let error = outcome.error {
                    throw WebKitBackend.Failure(message: "Could not load \(url.absoluteString): \(error)")
                }
                if outcome.timedOut {
                    note = "The load event did not fire within \(Int(WebKitBackend.loadTimeout))s; this is whatever had rendered. Re-snapshot (or wait_for_element) if content looks incomplete."
                }
                let settleMs = min(max(arguments["settleMs"]?.doubleValue ?? 300, 0), 10_000)
                await page.settle(settleMs / 1000)
            } else if name == "open_url" {
                note = "\(url.absoluteString) is already showing; nothing was reloaded (pass reload:true to reload)."
            }
        } else if name == "open_url" {
            throw ToolError.missingParameter("url")
        }
        return try await perform(name: name, arguments: arguments, target: target, page: page, note: note)
    }

    // MARK: - Tabs

    @MainActor
    static func listTabs(backend: WebKitBackend? = nil) -> JSONValue {
        let pages = (backend ?? WebKitBackend.shared).listPages()
        let tabs: [JSONValue] = pages.enumerated().map { idx, info in
            .object([
                "tabIndex": .int(idx),
                "profile": .string(info.profile),
                "page": .string(info.page),
                "title": .string(info.title),
                "url": .string(info.url),
                "active": .bool(info.active),
            ])
        }
        return WebPageDriver.formatTabList(backend: "webkit", browser: "webkit", tabs: tabs)
    }

    @MainActor
    static func closeTab(
        backend: WebKitBackend? = nil,
        arguments: JSONValue,
        target: WebKitTarget
    ) async -> JSONValue {
        let backend = backend ?? WebKitBackend.shared
        let pages = backend.listPages()
        if let tabIndex = arguments["tabIndex"]?.intValue {
            guard pages.indices.contains(tabIndex) else {
                return WebPageDriver.formatCloseTab(closed: 0, backend: "webkit", browser: "webkit", url: nil)
            }
            let hit = pages[tabIndex]
            backend.close(key: hit.key)
            await HandleRegistry.shared.evict(scope: .webkit(hit.key))
            return WebPageDriver.formatCloseTab(closed: 1, backend: "webkit", browser: "webkit", url: hit.url)
        }
        if let needle = arguments["urlContains"]?.stringValue, !needle.isEmpty {
            guard let hit = pages.first(where: { $0.url.localizedCaseInsensitiveContains(needle) }) else {
                return WebPageDriver.formatCloseTab(closed: 0, backend: "webkit", browser: "webkit", url: nil)
            }
            backend.close(key: hit.key)
            await HandleRegistry.shared.evict(scope: .webkit(hit.key))
            return WebPageDriver.formatCloseTab(closed: 1, backend: "webkit", browser: "webkit", url: hit.url)
        }
        let key = target.key
        guard let existing = backend.page(key: key) else {
            return WebPageDriver.formatCloseTab(closed: 0, backend: "webkit", browser: "webkit", url: nil)
        }
        let url = existing.currentURL
        backend.close(key: key)
        await HandleRegistry.shared.evict(scope: .webkit(key))
        return WebPageDriver.formatCloseTab(closed: 1, backend: "webkit", browser: "webkit", url: url)
    }

    // MARK: - Page-level tools (including selector- and coordinate-based actions)

    @MainActor
    private static func perform(
        name: String,
        arguments: JSONValue,
        target: WebKitTarget,
        page: WebKitPage,
        note: String?
    ) async throws -> JSONValue {
        switch name {
        case "open_url":
            return ToolResult.json(.object(await pageInfo(page, note: note)))

        case "snapshot":
            let interactive = try SearchScope.parseSnapshotMode(arguments)
            let limit = max(arguments["maxElements"]?.intValue ?? 300, 1)
            let result = try await collect(page, interactiveOnly: interactive, limit: limit, identifier: nil, commitHandles: true)
            let ids = await HandleRegistry.shared.replace(refs: result.refs, scope: .webkit(page.key))
            var fields = await pageInfo(page, note: note)
            fields["mode"] = .string(interactive ? "interactive" : "all")
            fields["count"] = .int(result.elements.count)
            fields["elements"] = .array(zip(ids, result.elements).map { id, element in element.withId(id) })
            if result.total > result.elements.count {
                fields["truncated"] = .bool(true)
                fields["matched"] = .int(result.total)
            }
            return ToolResult.json(.object(fields))

        case "read_all_text":
            let result = try await page.script(WebKitScripts.bodyText, inPageWorld: true)
            let raw = result["text"]?.stringValue ?? ""
            return WebJS.formatReadAllText(rawText: raw, backend: "webkit", maxResults: arguments["maxResults"]?.intValue)

        case "screenshot_window":
            return try await screenshot(page, arguments: arguments, rect: nil, note: note)

        case "set_window_bounds", "get_window_bounds":
            if name == "set_window_bounds",
               target.options.width == nil,
               target.options.height == nil,
               target.options.colorScheme == nil,
               target.options.scale == nil {
                throw ToolError.missingParameter("width and/or height (CSS pixels of the WebKit viewport)")
            }
            return ToolResult.json(.object(await pageInfo(page, note: note)))

        case "find_elements", "assert_visible", "assert_not_visible", "wait_for_element":
            return try await query(name: name, arguments: arguments, page: page)

        case "assert_value":
            return try await performAssertValue(arguments: arguments, page: page, ref: nil)

        case "click", "double_click":
            if let x = arguments["x"]?.doubleValue, let y = arguments["y"]?.doubleValue {
                try page.requireUsable()
                page.click(at: CGPoint(x: x, y: y), count: name == "double_click" ? 2 : 1)
                await page.settle(0.15)
                let method = name == "double_click" ? "webkit-coord-double-click" : "webkit-coord-click"
                return withDialogs(ToolResult.action(success: true, method: method), page)
            }
            let hit = try await resolveScratchSelector(arguments: arguments, page: page, tool: name)
            return try await performClick(
                page: page,
                isDouble: name == "double_click",
                nodeArgs: scratchArgs(index: hit.index),
                label: hit.label
            )

        case "type_text":
            guard let text = arguments["text"]?.stringValue else { throw ToolError.missingParameter("text") }
            let hit = try await resolveScratchSelector(arguments: arguments, page: page, tool: name)
            return try await performTypeText(
                page: page,
                text: text,
                append: arguments["append"]?.boolValue == true,
                nodeArgs: scratchArgs(index: hit.index),
                label: hit.label
            )

        case "read_text":
            let hit = try await resolveScratchSelector(arguments: arguments, page: page, tool: name)
            let result = try await page.script(WebKitScripts.readElement, arguments: scratchArgs(index: hit.index))
            try fail(result)
            return ToolResult.json(.object([
                "text": .string(result["text"]?.stringValue ?? hit.label),
                "backend": .string("webkit"),
            ]))

        case "screenshot_element":
            let hit = try await resolveScratchSelector(arguments: arguments, page: page, tool: name)
            return try await performElementScreenshot(page: page, arguments: arguments, nodeArgs: scratchArgs(index: hit.index))

        case "scroll":
            guard let deltaY = arguments["deltaY"]?.doubleValue else { throw ToolError.missingParameter("deltaY") }
            let deltaX = arguments["deltaX"]?.doubleValue ?? 0
            let selector = try WebSelector.parse(arguments)
            let position: JSONValue
            if !selector.isEmpty {
                let hit = try await resolveScratchSelector(arguments: arguments, page: page, tool: name)
                var args = scratchArgs(index: hit.index)
                args["dx"] = -deltaX
                args["dy"] = -deltaY
                position = try await page.script(WebKitScripts.scrollElement, arguments: args)
                try fail(position)
            } else {
                position = try await page.script(WebKitScripts.scrollBy, arguments: ["dx": -deltaX, "dy": -deltaY])
            }
            return ToolResult.json(.object([
                "backend": .string("webkit"),
                "scrollX": position["x"] ?? .null,
                "scrollY": position["y"] ?? .null,
            ]))

        case "send_shortcut":
            guard let keyName = arguments["key"]?.stringValue else { throw ToolError.missingParameter("key") }
            guard let key = WebKitKey.named(keyName) else { throw ToolError.invalidParameter("Unknown key: \(keyName)") }
            var flags: NSEvent.ModifierFlags = []
            for modifier in arguments["modifiers"]?.arrayValue?.compactMap(\.stringValue) ?? [] {
                switch modifier.lowercased() {
                case "cmd", "command": flags.insert(.command)
                case "shift": flags.insert(.shift)
                case "opt", "alt", "option": flags.insert(.option)
                case "ctrl", "control": flags.insert(.control)
                default: throw ToolError.invalidParameter("Unknown modifier: \(modifier)")
                }
            }
            page.key(key, modifiers: flags)
            await page.settle(0.1)
            return ToolResult.action(success: true, method: "webkit-key")

        case "run_app_code":
            guard let code = arguments["code"]?.stringValue else { throw ToolError.missingParameter("code") }
            try page.requireUsable()
            try CodeExecConsent.shared.require(
                backend: "webkit",
                urlString: page.currentURL,
                arguments: arguments,
                detail: "JavaScript inside the page"
            )
            return try await WebPageDriver.evaluateCode(code: code, arguments: arguments, backend: "webkit") { asStatements in
                let body = WebJS.asyncBody(for: code, asStatements: asStatements)
                return try await page.script(body, inPageWorld: true, timeout: 60)
            }

        default:
            throw Refusal(message: CapabilityRecord.unsupportedMessage(tool: name, backend: .webkit))
        }
    }

    // MARK: - Element-handle tools

    @MainActor
    private static func perform(name: String, arguments: JSONValue, ref: RoutedRef) async throws -> JSONValue {
        guard case .webkit(let key, let document, let index, _, let label) = ref else {
            throw WebKitBackend.Failure.stale
        }
        guard let page = WebKitBackend.shared.page(key: key) else { throw WebKitBackend.Failure.noPage(key) }
        page.touch()
        let (epoch, generation) = try split(document)
        guard epoch == page.epoch else { throw WebKitBackend.Failure.stale }
        let args = handleArgs(gen: generation, index: index)

        switch name {
        case "click", "double_click":
            return try await performClick(page: page, isDouble: name == "double_click", nodeArgs: args, label: label)

        case "type_text":
            guard let text = arguments["text"]?.stringValue else { throw ToolError.missingParameter("text") }
            return try await performTypeText(
                page: page,
                text: text,
                append: arguments["append"]?.boolValue == true,
                nodeArgs: args,
                label: label
            )

        case "read_text":
            let result = try await page.script(WebKitScripts.readElement, arguments: args)
            try fail(result)
            return ToolResult.json(.object(["text": .string(result["text"]?.stringValue ?? label), "backend": .string("webkit")]))

        case "read_all_text":
            let result = try await page.script(WebKitScripts.readElement, arguments: args)
            try fail(result)
            let raw = result["text"]?.stringValue ?? label
            return WebJS.formatReadAllText(rawText: raw, backend: "webkit", maxResults: arguments["maxResults"]?.intValue)

        case "assert_value":
            return try await performAssertValue(arguments: arguments, page: page, ref: ref)

        case "scroll":
            guard let deltaY = arguments["deltaY"]?.doubleValue else { throw ToolError.missingParameter("deltaY") }
            let deltaX = arguments["deltaX"]?.doubleValue ?? 0
            var scrollArgs = args
            scrollArgs["dx"] = -deltaX
            scrollArgs["dy"] = -deltaY
            let position = try await page.script(WebKitScripts.scrollElement, arguments: scrollArgs)
            try fail(position)
            return ToolResult.json(.object([
                "backend": .string("webkit"),
                "scrollX": position["x"] ?? .null,
                "scrollY": position["y"] ?? .null,
            ]))

        case "screenshot_element":
            return try await performElementScreenshot(page: page, arguments: arguments, nodeArgs: args)

        default:
            throw Refusal(message: CapabilityRecord.unsupportedMessage(tool: name, backend: .webkit))
        }
    }

    // MARK: - Shared element operations (handles & non-mutating scratch nodes)

    private static func handleArgs(gen: Int, index: Int) -> [String: Any] {
        ["gen": gen, "index": index, "useScratch": false]
    }

    private static func scratchArgs(index: Int) -> [String: Any] {
        ["gen": 0, "index": index, "useScratch": true]
    }

    @MainActor
    private static func performClick(
        page: WebKitPage,
        isDouble: Bool,
        nodeArgs: [String: Any],
        label: String
    ) async throws -> JSONValue {
        let point = try await page.script(WebKitScripts.clickPoint, arguments: nodeArgs)
        try fail(point)
        if let reason = point["notClickable"]?.stringValue {
            throw Refusal(message: "'\(label)' is not clickable: \(reason).")
        }
        if point["native"]?.boolValue == true {
            throw Refusal(message: "'\(label)' is a native control (select, file or date picker): its menu cannot be shown off screen. For a select, type_text with the option's text sets it.")
        }
        var method = isDouble ? "webkit-double-click" : "webkit-click"
        var extra: [String: JSONValue] = [:]
        if point["ok"]?.boolValue == true, let x = point["x"]?.doubleValue, let y = point["y"]?.doubleValue {
            page.click(at: CGPoint(x: x, y: y), count: isDouble ? 2 : 1)
        } else {
            let clicked = try await page.script(WebKitScripts.domClick, arguments: nodeArgs)
            try fail(clicked)
            method = "webkit-dom-click"
            extra["note"] = .string("'\(label)' is covered by <\(point["covered"]?.stringValue ?? "another element")> at its centre, so a pointer click could not land; the element's own click handler was run instead.")
        }
        await page.settle(0.15)
        return withDialogs(ToolResult.action(success: true, method: method, extra: extra), page)
    }

    @MainActor
    private static func performTypeText(
        page: WebKitPage,
        text: String,
        append: Bool,
        nodeArgs: [String: Any],
        label: String
    ) async throws -> JSONValue {
        var prepArgs = nodeArgs
        prepArgs["text"] = text
        prepArgs["append"] = append
        let prepared = try await page.script(WebKitScripts.prepareTyping, arguments: prepArgs)
        try fail(prepared)
        if let error = prepared["error"]?.stringValue {
            throw Refusal(message: "'\(label)': \(error).")
        }
        if prepared["handled"]?.boolValue == true {
            return ToolResult.action(success: true, method: "webkit-select", extra: ["selected": prepared["selected"] ?? .null])
        }
        guard prepared["focused"]?.boolValue == true else {
            throw Refusal(message: "Could not focus '\(label)' for typing (it may be disabled, hidden, or non-editable).")
        }
        if !(append && text.isEmpty) {
            page.type(text)
        }
        let hasControlKey = text.contains("\n") || text.contains("\r") || text.contains("\t")
        if hasControlKey {
            try await Task.sleep(nanoseconds: 150_000_000)
        } else if let before = prepared["before"]?.stringValue {
            let expected = append ? before + text : text
            // When replacing with identical text, give queued keystrokes a tick to drain before reading back.
            if !append && text == before {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            let deadline = Date().addingTimeInterval(min(max(1.5, Double(text.count) * 0.03), 5.0))
            var lastSeen: String?
            var stableCount = 0
            while Date() < deadline {
                try Task.checkCancellation()
                if let read = try? await page.script(WebKitScripts.readElement, arguments: nodeArgs) {
                    if read["stale"]?.boolValue == true { break }
                    if let current = read["text"]?.stringValue {
                        if current == expected { break }
                        if current != before {
                            if current == lastSeen {
                                stableCount += 1
                                if stableCount >= 4 { break }
                            } else {
                                lastSeen = current
                                stableCount = 0
                            }
                        }
                    }
                }
                try await Task.sleep(nanoseconds: 25_000_000)
            }
        } else {
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        return withDialogs(ToolResult.action(success: true, method: "webkit-type"), page)
    }

    @MainActor
    private static func performElementScreenshot(
        page: WebKitPage,
        arguments: JSONValue,
        nodeArgs: [String: Any]
    ) async throws -> JSONValue {
        let rect = try await page.script(WebKitScripts.elementRect, arguments: nodeArgs)
        try fail(rect)
        guard let x = rect["x"]?.doubleValue, let y = rect["y"]?.doubleValue,
              let w = rect["w"]?.doubleValue, let h = rect["h"]?.doubleValue else {
            throw WebKitBackend.Failure.stale
        }
        let clipped = CGRect(x: x, y: y, width: w, height: h).intersection(CGRect(origin: .zero, size: page.viewport))
        guard clipped.width >= 1, clipped.height >= 1 else {
            throw Refusal(message: "The element lies outside the viewport or has no area, so there is nothing to crop. Scroll it into view first.")
        }
        return try await screenshot(page, arguments: arguments, rect: clipped, note: nil)
    }

    /// Resolve a selector into WebKit's non-mutating scratch bucket (`commitHandles: false`),
    /// leaving all live snapshot handles in `window.__ac.nodes` completely intact.
    @MainActor
    private static func resolveScratchSelector(
        arguments: JSONValue,
        page: WebKitPage,
        tool: String
    ) async throws -> (index: Int, label: String) {
        let selector = try WebSelector.parse(arguments)
        guard !selector.isEmpty else {
            throw Refusal(message: "\(tool) on a WebKit page needs an elementId or a selector (labelContains, role, identifier, title, description).")
        }
        let timeout = min(max(arguments["timeout"]?.doubleValue ?? 0, 0), 60)
        let outcome = try await Polling.until(timeout: timeout, interval: 0.25) {
            let collected = try await collect(page, interactiveOnly: false, limit: 2000, identifier: selector.identifier, commitHandles: false)
            let matched = select(collected, selector: selector)
            if let first = matched.first,
               case .webkit(_, _, let idx, _, let label) = collected.refs[first] {
                return ((idx, label) as (Int, String)?, true)
            }
            return (nil, false)
        }
        guard let hit = outcome.value else {
            throw Refusal(message: "No WebKit element matched \(selector.summary)")
        }
        return hit
    }

    @MainActor
    private static func performAssertValue(
        arguments: JSONValue,
        page: WebKitPage,
        ref: RoutedRef?
    ) async throws -> JSONValue {
        let expectation = try ValueAssertion.parse(arguments)
        let selector = ref == nil ? try WebSelector.parse(arguments) : WebSelector()
        if ref == nil && selector.isEmpty {
            throw ToolError.invalidParameter("assert_value needs an elementId or a selector (role, identifier, title, description, labelContains)")
        }
        let timeout = min(max(arguments["timeout"]?.doubleValue ?? 7, 0), 300)
        let pollInterval = max(arguments["pollInterval"]?.doubleValue ?? 0.5, 0.1)

        struct Tick: Sendable {
            var observed: ValueAssertion.Observed?
            var failures: [String]
        }

        let result = try await Polling.until(timeout: timeout, interval: pollInterval) {
            let nodeArgs: [String: Any]
            if let ref, case .webkit(_, let document, let index, _, _) = ref {
                let (epoch, gen) = try split(document)
                guard epoch == page.epoch else { throw WebKitBackend.Failure.stale }
                nodeArgs = handleArgs(gen: gen, index: index)
            } else {
                let collected = try await collect(page, interactiveOnly: false, limit: 2000, identifier: selector.identifier, commitHandles: false)
                let matched = select(collected, selector: selector)
                guard let first = matched.first,
                      case .webkit(_, _, let idx, _, _) = collected.refs[first] else {
                    return (Tick(observed: nil, failures: ["element not found (\(selector.summary))"]), false)
                }
                nodeArgs = scratchArgs(index: idx)
            }
            let raw = try await page.script(WebKitScripts.readState, arguments: nodeArgs)
            try fail(raw)
            let observed = ValueAssertion.Observed(
                value: raw["value"]?.stringValue ?? "",
                enabled: raw["enabled"]?.boolValue ?? true,
                focused: raw["focused"]?.boolValue ?? false,
                checked: raw["checked"]?.boolValue
            )
            let failures = expectation.mismatches(for: observed)
            return (Tick(observed: observed, failures: failures), failures.isEmpty)
        }

        guard result.satisfied, let observed = result.value.observed else {
            return ToolResult.error("assert_value FAILED after \(timeout)s: \(result.value.failures.joined(separator: "; "))")
        }
        var fields: [String: JSONValue] = [
            "passed": .bool(true),
            "value": .string(observed.value),
            "enabled": .bool(observed.enabled),
            "focused": .bool(observed.focused),
            "elapsed": .double(result.elapsed),
            "backend": .string("webkit"),
        ]
        if let checked = observed.checked { fields["checked"] = .bool(checked) }
        return ToolResult.json(.object(fields))
    }

    // MARK: - Snapshots

    struct Collected: Sendable {
        var refs: [RoutedRef]
        var elements: [JSONValue]
        var total: Int
        var raw: [JSONValue]
    }

    @MainActor
    private static func collect(
        _ page: WebKitPage,
        interactiveOnly: Bool,
        limit: Int,
        identifier: String?,
        commitHandles: Bool
    ) async throws -> Collected {
        try page.requireUsable()
        let result = try await page.script(WebKitScripts.snapshot, arguments: [
            "interactiveOnly": interactiveOnly,
            "max": limit,
            "identifier": identifier.map { WebSelector.cssSelector(forIdentifier: $0) } ?? NSNull(),
            "commitHandles": commitHandles,
        ])
        guard let generation = result["gen"]?.intValue, let items = result["elements"]?.arrayValue else {
            throw WebKitBackend.Failure(message: "The page returned no element list.")
        }
        let document = "\(page.epoch).\(generation)"
        var refs: [RoutedRef] = []
        var elements: [JSONValue] = []
        for item in items {
            guard let index = item["i"]?.intValue else { continue }
            let role = item["role"]?.stringValue ?? "generic"
            let label = item["label"]?.stringValue ?? ""
            refs.append(.webkit(page: page.key, document: document, index: index, role: role, label: label))
            var fields: [String: JSONValue] = [
                "role": .string(role),
                "enabled": .bool(item["enabled"]?.boolValue ?? true),
                "frame": .object([
                    "x": item["x"] ?? .double(0), "y": item["y"] ?? .double(0),
                    "w": item["w"] ?? .double(0), "h": item["h"] ?? .double(0),
                ]),
            ]
            if !label.isEmpty { fields["label"] = .string(label) }
            if let value = item["value"], value != .string("") { fields["value"] = value }
            if let checked = item["checked"] { fields["checked"] = checked }
            elements.append(.object(fields))
        }
        return Collected(refs: refs, elements: elements, total: result["total"]?.intValue ?? elements.count, raw: items)
    }

    // MARK: - Selector tools (non-mutating during polling & assert_not_visible)

    @MainActor
    private static func query(name: String, arguments: JSONValue, page: WebKitPage) async throws -> JSONValue {
        let selector = try WebSelector.parse(arguments)
        if selector.isEmpty && name != "find_elements" {
            throw ToolError.invalidParameter("\(name) needs a selector: role, identifier, title, titleContains, description, descriptionContains or labelContains")
        }
        let defaultTimeout: Double = name == "wait_for_element" ? 10 : name == "find_elements" ? 0 : 7
        let timeout = min(max(arguments["timeout"]?.doubleValue ?? defaultTimeout, 0), 300)
        let pollInterval = max(arguments["pollInterval"]?.doubleValue ?? 0.5, 0.1)
        let wantPresent = name != "assert_not_visible"

        struct PollState: Sendable {
            var matched: [Int]
        }

        // Poll without mutating `window.__ac.nodes` so live snapshot elementIds stay valid!
        let pollResult = try await Polling.until(timeout: timeout, interval: pollInterval) {
            let collected = try await collect(page, interactiveOnly: false, limit: 2000, identifier: selector.identifier, commitHandles: false)
            let matched = select(collected, selector: selector)
            let satisfied = wantPresent ? !matched.isEmpty : matched.isEmpty
            return (PollState(matched: matched), satisfied)
        }

        let elapsed = pollResult.elapsed
        let backend = JSONValue.string("webkit")
        switch name {
        case "assert_not_visible":
            guard pollResult.satisfied else {
                return ToolResult.error("assert_not_visible FAILED: element matching \(selector.summary) was still present after \(timeout)s")
            }
            return ToolResult.json(.object(["passed": .bool(true), "elapsed": .double(elapsed), "backend": backend]))

        case "assert_visible", "wait_for_element":
            guard pollResult.satisfied else {
                if name == "assert_visible" {
                    return ToolResult.error("assert_visible FAILED: no element matched \(selector.summary) within \(timeout)s")
                }
                return ToolResult.json(.object([
                    "found": .bool(false),
                    "elapsed": .double(elapsed),
                    "message": .string("Element not found within \(timeout)s timeout"),
                    "backend": backend,
                ]))
            }
            // Commit handles once matched so returned `id` is live and valid.
            let committed = try await collect(page, interactiveOnly: false, limit: 2000, identifier: selector.identifier, commitHandles: true)
            let matched = select(committed, selector: selector)
            guard let first = matched.first else {
                if name == "assert_visible" {
                    return ToolResult.error("assert_visible FAILED: no element matched \(selector.summary) within \(timeout)s")
                }
                return ToolResult.json(.object([
                    "found": .bool(false),
                    "elapsed": .double(elapsed),
                    "message": .string("Element disappeared before handle capture"),
                    "backend": backend,
                ]))
            }
            let ids = await HandleRegistry.shared.replace(refs: committed.refs, scope: .webkit(page.key))
            var fields: [String: JSONValue] = [
                name == "assert_visible" ? "passed" : "found": .bool(true),
                "id": .string(ids[first]),
                "elapsed": .double(elapsed),
                "backend": backend,
            ]
            if case .webkit(_, _, _, let role, let label) = committed.refs[first] {
                fields["role"] = .string(role)
                if !label.isEmpty { fields["label"] = .string(label) }
            }
            return ToolResult.json(.object(fields))

        default:
            // find_elements: commit handles so returned element IDs can be clicked immediately.
            let committed = try await collect(page, interactiveOnly: false, limit: 2000, identifier: selector.identifier, commitHandles: true)
            let matched = select(committed, selector: selector)
            let ids = await HandleRegistry.shared.replace(refs: committed.refs, scope: .webkit(page.key))
            let limit = max(arguments["maxResults"]?.intValue ?? 20, 0)
            let shown = Array(matched.prefix(limit))
            return ToolResult.json(.object([
                "backend": backend,
                "count": .int(matched.count),
                "elements": .array(shown.map { committed.elements[$0].withId(ids[$0]) }),
            ]))
        }
    }

    static func select(_ collected: Collected, selector: WebSelector) -> [Int] {
        var hits: [Int] = []
        for (position, ref) in collected.refs.enumerated() {
            guard case .webkit(_, _, _, let role, let label) = ref else { continue }
            let hasIdent = collected.raw[position]["ident"]?.boolValue == true
            if selector.matches(role: role, label: label, hasIdentifier: hasIdent) {
                hits.append(position)
            }
        }
        guard let index = selector.index else { return hits }
        return hits.indices.contains(index) ? [hits[index]] : []
    }

    // MARK: - Screenshots

    @MainActor
    private static func screenshot(
        _ page: WebKitPage,
        arguments: JSONValue,
        rect: CGRect?,
        note: String?
    ) async throws -> JSONValue {
        var notes: [String] = []
        if let note { notes.append(note) }
        let encoding = try CaptureTools.parseEncodingParams(from: arguments)
        var original: CGSize?
        if rect == nil, arguments["fullPage"]?.boolValue == true {
            let state = try await page.script(WebKitScripts.pageState, inPageWorld: true)
            let content = CGFloat(state["scrollHeight"]?.doubleValue ?? Double(page.viewport.height))
            let budget = 60_000_000 / (page.viewport.width * page.scale * page.scale * 4)
            let height = min(max(content, page.viewport.height), budget.rounded(.down), WebKitBackend.maxViewportSide * 4)
            if height > page.viewport.height {
                original = page.viewport
                page.apply(.init(height: min(height, WebKitBackend.maxViewportSide)))
                if height > WebKitBackend.maxViewportSide {
                    notes.append("Full page capped at \(Int(WebKitBackend.maxViewportSide)) CSS px tall.")
                }
                await page.settle(0.4)
            }
        }
        defer { if let original { page.apply(.init(width: original.width, height: original.height)) } }
        let image = try await page.image(rect: rect)
        let encoded = try ImageEncoder.encode(
            image,
            maxLongestSide: encoding.maxLongestSide,
            format: encoding.format,
            quality: encoding.quality
        )
        let state = await page.state()
        if state["visibility"]?.stringValue == "hidden" {
            notes.append("This page reports document.hidden=true (the visibility SPI is unavailable), so pages that stop polling while hidden may show skeletons.")
        }
        notes.append(contentsOf: page.takeDialogs().map { "Dialog answered for the page: \($0)" })
        return try WebJS.formatScreenshotResult(
            data: encoded.data,
            mimeType: encoded.mimeType,
            format: encoding.format,
            outputPath: encoding.outputPath,
            backend: "webkit",
            notices: notes
        )
    }

    // MARK: - Shared

    @MainActor
    private static func pageInfo(_ page: WebKitPage, note: String?) async -> [String: JSONValue] {
        let state = await page.state()
        var fields: [String: JSONValue] = [
            "backend": .string("webkit"),
            "page": .string(page.key),
            "url": .string(page.currentURL ?? ""),
            "title": state["title"] ?? .string(""),
            "loaded": .bool(page.loaded),
            "viewport": .object([
                "width": .double(Double(page.viewport.width)), "height": .double(Double(page.viewport.height)),
                "deviceScaleFactor": .double(Double(page.scale)), "colorScheme": .string(page.colorScheme.rawValue),
            ]),
            "visibility": state["visibility"] ?? .string("unknown"),
        ]
        if let status = page.statusCode { fields["status"] = .int(status) }
        var notes: [String] = []
        if let note { notes.append(note) }
        if state["visibility"]?.stringValue == "hidden" {
            notes.append("The page reports document.hidden=true: WebKit's visibility override is unavailable on this macOS, so polling pages may stall and screenshots may show skeletons.")
        }
        if !page.scaleSPI { notes.append("deviceScaleFactor is not available on this macOS; the display's scale is used.") }
        let dialogs = page.takeDialogs()
        if !dialogs.isEmpty { fields["dialogs"] = .array(dialogs.map { .string($0) }) }
        let blocked = page.takeBlocked()
        if !blocked.isEmpty {
            fields["blocked"] = .array(blocked.map { .string($0) })
            notes.append("This view refused what the page asked for (see blocked): it only follows http(s) links and popups and never downloads.")
        }
        notes.append("Pages close after \(Int(WebKitBackend.idleLimit / 60)) minutes without a call.")
        fields["note"] = .string(notes.joined(separator: " "))
        return fields
    }

    @MainActor
    private static func withDialogs(_ result: JSONValue, _ page: WebKitPage) -> JSONValue {
        var result = result
        let dialogs = page.takeDialogs()
        if !dialogs.isEmpty {
            result = ToolResult.appendingNotice("Dialog answered for the page: " + dialogs.joined(separator: "; "), to: result)
        }
        let blocked = page.takeBlocked()
        if !blocked.isEmpty {
            result = ToolResult.appendingNotice("Refused for the page: " + blocked.joined(separator: "; "), to: result)
        }
        return result
    }

    private static func split(_ document: String) throws -> (Int, Int) {
        let parts = document.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 2 else { throw WebKitBackend.Failure.stale }
        return (parts[0], parts[1])
    }

    /// The page-side scripts answer `{stale:true}` when the node or its snapshot is gone.
    private static func fail(_ result: JSONValue) throws {
        if result["stale"]?.boolValue == true { throw WebKitBackend.Failure.stale }
    }
}

private extension JSONValue {
    func withId(_ id: String) -> JSONValue {
        guard case .object(var fields) = self else { return self }
        fields["id"] = .string(id)
        return .object(fields)
    }
}
