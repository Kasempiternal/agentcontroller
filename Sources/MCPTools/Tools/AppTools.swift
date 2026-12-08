import AppKit
import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer
import ScreenCapture

struct AppTools {
    /// `NSRunningApplication.hide()/unhide()` return values are unreliable (false even
    /// when the request lands, especially right after a background launch). Send the
    /// request, then poll the app's actual `isHidden` state briefly and report THAT.
    static func setHiddenVerified(pid: pid_t, hidden: Bool) async throws -> Bool {
        _ = await MainActor.run { hidden ? AppManager.hide(pid: pid) : AppManager.unhide(pid: pid) }
        let result = try await Polling.until(timeout: 1.0, interval: 0.1) {
            let state = await MainActor.run { NSRunningApplication(processIdentifier: pid)?.isHidden ?? false }
            return (state, state == hidden)
        }
        return result.value
    }

    /// How long `reset_app_state` waits for a quit request to take effect.
    static let quitTimeout: TimeInterval = 5

    /// Polls `condition` every `interval` seconds until it holds or `timeout` passes.
    /// Always checks at least once, even when `timeout == 0`.
    static func waitUntil(
        timeout: TimeInterval,
        interval: TimeInterval = 0.1,
        _ condition: @escaping () async -> Bool
    ) async throws -> Bool {
        let outcome = try await Polling.until(timeout: timeout, interval: interval) {
            let ok = await condition()
            return (ok, ok)
        }
        return outcome.satisfied
    }

    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "list_apps",
            description: "List running applications with name, bundleId, pid, isActive, and isHidden.",
            inputSchema: ToolSchemas.object([:]),
            handler: { _ in
                let apps = await MainActor.run { AppManager.listRunningApps() }
                let appList: [JSONValue] = apps.map { app in
                    .object([
                        "name": .string(app.name),
                        "bundleId": .string(app.bundleIdentifier ?? ""),
                        "pid": .int(Int(app.pid)),
                        "isActive": .bool(app.isActive),
                        "isHidden": .bool(app.isHidden),
                    ])
                }
                return ToolResult.json(.array(appList))
            }
        ))

        registry.register(.init(
            name: "launch_app",
            description: "Launch an application by bundleId or executable/bundle path without activating it by default. Pass paths to open documents/folders in the background.",
            inputSchema: ToolSchemas.object([
                "bundleId": .object([
                    "type": .string("string"),
                    "description": .string("Bundle identifier (e.g. 'com.apple.TextEdit')"),
                ]),
                "path": .object([
                    "type": .string("string"),
                    "description": .string("Application bundle or executable path"),
                ]),
                "paths": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("File or folder paths to open in the app at launch"),
                ]),
                "arguments": .object([
                    "type": .string("array"),
                    "items": .object(["type": .string("string")]),
                    "description": .string("Optional launch arguments"),
                ]),
                "foreground": ToolSchemas.foregroundProperty["foreground"]!,
            ]),
            handler: { args in
                let foreground = args?["foreground"]?.boolValue ?? false
                let paths = args?["paths"]?.arrayValue?.compactMap(\.stringValue) ?? []
                let launchArgs = args?["arguments"]?.arrayValue?.compactMap(\.stringValue) ?? []

                let appURL: URL
                let requestedBundleId = args?["bundleId"]?.stringValue
                if let path = args?["path"]?.stringValue, !path.isEmpty {
                    let expanded = (path as NSString).expandingTildeInPath
                    guard FileManager.default.fileExists(atPath: expanded) else {
                        return ToolResult.error("Application path does not exist: \(path)")
                    }
                    appURL = URL(fileURLWithPath: expanded)
                } else if let bundleId = requestedBundleId, !bundleId.isEmpty {
                    guard let resolved = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) else {
                        return ToolResult.error("Application not found: \(bundleId)")
                    }
                    appURL = resolved
                } else {
                    throw ToolError.missingParameter("bundleId or path")
                }

                let launched: (name: String, bundleId: String, pid: pid_t)
                if launchArgs.isEmpty, let bundleId = requestedBundleId, args?["path"]?.stringValue == nil {
                    let app = try await AppManager.launch(bundleIdentifier: bundleId, activates: foreground, paths: paths)
                    launched = (app.name, app.bundleIdentifier ?? bundleId, app.pid)
                } else {
                    let config = NSWorkspace.OpenConfiguration()
                    config.activates = foreground
                    if !launchArgs.isEmpty { config.arguments = launchArgs }
                    let opened: NSRunningApplication
                    if paths.isEmpty {
                        opened = try await NSWorkspace.shared.openApplication(at: appURL, configuration: config)
                    } else {
                        let missing = paths.filter { !FileManager.default.fileExists(atPath: ($0 as NSString).expandingTildeInPath) }
                        guard missing.isEmpty else {
                            return ToolResult.error("Path(s) do not exist: \(missing.joined(separator: ", "))")
                        }
                        let fileURLs = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
                        opened = try await NSWorkspace.shared.open(fileURLs, withApplicationAt: appURL, configuration: config)
                    }
                    if foreground {
                        FocusWatcher.shared.expectActivation(pid: opened.processIdentifier)
                    }
                    FocusWatcher.shared.noteDriven(pid: opened.processIdentifier)
                    try await Task.sleep(for: .milliseconds(500))
                    launched = (
                        opened.localizedName ?? appURL.deletingPathExtension().lastPathComponent,
                        opened.bundleIdentifier ?? requestedBundleId ?? "",
                        opened.processIdentifier
                    )
                }

                await ShareableContentCache.shared.invalidate()
                var fields: [String: JSONValue] = [
                    "name": .string(launched.name),
                    "bundleId": .string(launched.bundleId),
                    "pid": .int(Int(launched.pid)),
                    "activated": .bool(foreground),
                ]
                if !paths.isEmpty {
                    fields["opened"] = .array(paths.map { .string($0) })
                }
                return ToolResult.json(.object(fields))
            }
        ))

        registry.register(.init(
            name: "hide_app",
            description: "Hide all windows of a running application (Cmd+H equivalent) while keeping background AX and window captures working.",
            inputSchema: ToolSchemas.object(ToolSchemas.appAndPID),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let hidden = try await setHiddenVerified(pid: pid, hidden: true)
                await ShareableContentCache.shared.invalidate()
                return ToolResult.action(success: hidden, method: "hide", extra: [
                    "isHidden": .bool(hidden),
                ])
            }
        ))

        registry.register(.init(
            name: "unhide_app",
            description: "Unhide a hidden application's windows without activating it or stealing keyboard focus.",
            inputSchema: ToolSchemas.object(ToolSchemas.appAndPID),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let hidden = try await setHiddenVerified(pid: pid, hidden: false)
                await ShareableContentCache.shared.invalidate()
                return ToolResult.action(success: !hidden, method: "unhide", extra: [
                    "isHidden": .bool(hidden),
                ])
            }
        ))

        registry.register(.init(
            name: "quit_app",
            description: "Quit a running application (or force-terminate with force:true).",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "force": .object([
                        "type": .string("boolean"),
                        "description": .string("Force terminate the process if graceful quit is ignored"),
                        "default": .bool(false),
                    ]),
                ]
            )),
            handler: { args in
                let pid: pid_t
                do {
                    pid = try await (args ?? .object([:])).resolvePID()
                } catch ToolError.appNotFound(let name) {
                    return ToolResult.error("App not found or not running: \(name)")
                }
                let force = args?["force"]?.boolValue == true
                let success = await MainActor.run { () -> Bool in
                    guard let app = NSRunningApplication(processIdentifier: pid) else { return false }
                    return force ? app.forceTerminate() : app.terminate()
                }
                await ElementHandleStore.shared.evict(pid: pid)
                await ShareableContentCache.shared.invalidate()
                return ToolResult.action(success: success, method: force ? "force-terminate" : "terminate")
            }
        ))

        registry.register(.init(
            name: "activate_app",
            description: "Bring a running application to the foreground. Refused while Focus Guard is enabled.",
            inputSchema: ToolSchemas.object(ToolSchemas.appAndPID),
            handler: { args in
                let pid: pid_t
                do {
                    pid = try await (args ?? .object([:])).resolvePID()
                } catch ToolError.appNotFound(let name) {
                    return ToolResult.error("App not found or not running: \(name)")
                }
                let success = await MainActor.run { AppManager.activate(pid: pid) }
                await ShareableContentCache.shared.invalidate()
                return ToolResult.action(success: success, method: "activate")
            }
        ))

        registry.register(.init(
            name: "open_url",
            description: "Open a URL in the requested or default browser without activating it by default. Supports browser:'webkit' (off-screen WebKit), browser:'safari' (background window), Chrome CDP background tabs, or headless:true.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.webBrowser,
                ToolSchemas.foregroundProperty
            ), required: ["url"]),
            handler: { args in
                guard let urlStr = args?["url"]?.stringValue else {
                    throw ToolError.missingParameter("url")
                }
                guard let url = URL(string: urlStr), url.scheme != nil else {
                    return ToolResult.error("Invalid URL: \(urlStr)")
                }
                let foreground = args?["foreground"]?.boolValue ?? false
                let config = NSWorkspace.OpenConfiguration()
                config.activates = foreground

                let isWeb = ["http", "https"].contains(url.scheme?.lowercased() ?? "")
                let named = args?["browser"]?.stringValue
                    ?? args?["app"]?.stringValue.flatMap { BrowserResolver.isBrowserName($0) ? $0 : nil }
                if isWeb, let named, BrowserResolver.named(named) == nil {
                    return ToolResult.error("Browser '\(named)' is not installed. Installed default: \(BrowserResolver.systemDefault()?.name ?? "unknown"). Not falling back to another browser.")
                }
                if isWeb, let browser = named.flatMap(BrowserResolver.named) ?? BrowserResolver.systemDefault() {
                    do {
                        var fallbackNote: String?
                        switch foreground ? .notApplicable : try await SafariWindows.navigate(url, in: browser, timeout: 0, waitForLoad: false) {
                        case .handled(let inWindow):
                            guard let agent = inWindow.agentWindow else { break }
                            return ToolResult.action(success: true, method: "safari-window", extra: [
                                "url": .string(urlStr),
                                "handler": .string(browser.bundleId),
                                "browser": .string(browser.name),
                                "activated": .bool(false),
                                "window": .int(agent.id),
                                "freshWindow": .bool(agent.created),
                                "because": .string(agent.because.rawValue),
                                "note": .string(SafariWindowPolicy.freshNotice(
                                    page: url, browser: browser.name, id: agent.id, because: agent.because, created: agent.created)),
                            ])
                        case .fellBack(let note):
                            fallbackNote = note
                        case .notApplicable:
                            break
                        }
                        let app = try await BrowserNavigator.open(url, in: browser, activates: foreground)
                        var extra: [String: JSONValue] = [
                            "url": .string(urlStr),
                            "handler": .string(app.bundleIdentifier ?? browser.bundleId),
                            "browser": .string(browser.name),
                            "activated": .bool(foreground),
                        ]
                        if let fallbackNote { extra["note"] = .string(fallbackNote) }
                        return ToolResult.action(success: true, method: "workspace", extra: extra)
                    } catch let error as SafariWindowError {
                        return ToolResult.error(error.message)
                    } catch {
                        return ToolResult.error("\(browser.name) could not open \(urlStr) (\(error.localizedDescription))")
                    }
                }
                do {
                    let handler = try await NSWorkspace.shared.open(url, configuration: config)
                    return ToolResult.action(success: true, method: "workspace", extra: [
                        "url": .string(urlStr),
                        "handler": .string(handler.bundleIdentifier ?? handler.localizedName ?? "unknown"),
                        "activated": .bool(foreground),
                    ])
                } catch {
                    return ToolResult.error("No handler could open URL: \(urlStr) (\(error.localizedDescription))")
                }
            }
        ))

        registry.register(.init(
            name: "reset_app_state",
            description: "Quit an application and wait up to 5s for exit. When wipeData:true and the app is sandboxed, deletes its Data container after confirming no instances remain.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "wipeData": .object([
                        "type": .string("boolean"),
                        "description": .string("DESTRUCTIVE: delete sandbox Data container after quitting"),
                        "default": .bool(false),
                    ]),
                ]
            )),
            handler: { args in
                let appStr = args?["app"]?.stringOrIntValue ?? args?["pid"]?.stringOrIntValue
                guard let appStr, !appStr.isEmpty else {
                    throw ToolError.missingParameter("app (or pid)")
                }
                let wipeData = args?["wipeData"]?.boolValue ?? false

                let runningPID = AppManager.resolvePID(from: appStr)
                let bundleId: String? = await MainActor.run { () -> String? in
                    if let pid = runningPID,
                       let app = NSRunningApplication(processIdentifier: pid),
                       let bid = app.bundleIdentifier {
                        return bid
                    }
                    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: appStr) != nil {
                        return appStr
                    }
                    return nil
                }

                var quit = false
                var terminated = true
                if let pid = runningPID {
                    quit = await MainActor.run { AppManager.quit(pid: pid) }
                    terminated = try await waitUntil(timeout: quitTimeout) {
                        await MainActor.run { NSRunningApplication(processIdentifier: pid)?.isTerminated ?? true }
                    }
                    await ElementHandleStore.shared.evict(pid: pid)
                    await ShareableContentCache.shared.invalidate()
                }

                var fields: [String: JSONValue] = [
                    "quit": .bool(quit),
                    "wiped": .bool(false),
                ]
                if let bundleId { fields["bundleId"] = .string(bundleId) }

                guard terminated else {
                    return ToolResult.error("\(appStr) is still running \(Int(quitTimeout))s after the quit request, likely due to a 'Save changes?' sheet or blocking dialog. Dismiss it (or force-quit the app) and retry.\(wipeData ? " Nothing was deleted." : "")")
                }

                guard wipeData else {
                    return ToolResult.action(success: true, method: "quit", extra: fields)
                }

                guard let bundleId else {
                    return ToolResult.error("Cannot wipe data: could not resolve a bundle ID for '\(appStr)'")
                }

                let othersRunning = await MainActor.run {
                    NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).contains { !$0.isTerminated }
                }
                guard !othersRunning else {
                    return ToolResult.error("Refusing to wipe data: another instance of \(bundleId) is still running and uses the same container. Quit it first. Nothing was deleted.")
                }

                let home = FileManager.default.homeDirectoryForCurrentUser
                let dataDir = home.appendingPathComponent("Library/Containers/\(bundleId)/Data", isDirectory: true)
                guard FileManager.default.fileExists(atPath: dataDir.path) else {
                    fields["wiped"] = .bool(false)
                    fields["note"] = .string("No sandbox container at \(dataDir.path); nothing removed (app may be unsandboxed).")
                    return ToolResult.action(success: true, method: "quit", extra: fields)
                }
                do {
                    try FileManager.default.removeItem(at: dataDir)
                    fields["wiped"] = .bool(true)
                    fields["removed"] = .string(dataDir.path)
                    return ToolResult.action(success: true, method: "wipe", extra: fields)
                } catch {
                    return ToolResult.error("Quit ok but failed to remove container data: \(error.localizedDescription)")
                }
            }
        ))
    }
}
