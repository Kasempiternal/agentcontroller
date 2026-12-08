import ApplicationServices
import Foundation
import AccessibilityEngine
import CoreJSON
import MCPServer
import ScreenCapture

struct CaptureTools {
    /// Parse and validate shared encoding params, failing closed on unknown `format`.
    static func parseEncodingParams(from args: JSONValue?) throws -> (maxLongestSide: Int?, format: ImageFormat, quality: CGFloat, outputPath: String?) {
        let cap = args?["maxLongestSide"]?.intValue
            ?? args?["maxWidth"]?.intValue
            ?? WindowCapturer.defaultMaxLongestSide
        let format: ImageFormat
        if let rawFormat = args?["format"]?.stringValue {
            switch rawFormat.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "jpeg", "jpg": format = .jpeg
            case "png": format = .png
            default:
                throw ToolError.invalidParameter("format must be 'jpeg' or 'png', got '\(rawFormat)'")
            }
        } else {
            format = .jpeg
        }
        let quality = CGFloat(args?["quality"]?.doubleValue ?? Double(WebJS.defaultJPEGQuality))
        let outputPath = args?["outputPath"]?.stringValue
        return (cap, format, quality, outputPath)
    }

    static func register(in registry: ToolRegistry) {
        registry.register(.init(
            name: "screenshot_window",
            description: "Capture a screenshot of an application window or web page in the background. Supports fullPage:true (WebKit/CDP) and outputPath file saving (default JPEG 1280px, quality 0.75).",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "windowTitle": .object(["type": .string("string"), "description": .string("Specific window title (optional; default focused window)")]),
                    "windowIndex": .object(["type": .string("integer"), "description": .string("0-based window index from list_windows")]),
                    "fullPage": .object(["type": .string("boolean"), "description": .string("WebKit/CDP only: capture full scrollable page height"), "default": .bool(false)]),
                ],
                ToolSchemas.captureEncoding
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                let enc = try parseEncodingParams(from: args)

                if args?["windowTitle"]?.stringValue == nil, args?["windowIndex"]?.intValue == nil,
                   let blocked = await SafariWindows.captureBlocker(pid: pid) {
                    return ToolResult.error(blocked)
                }

                let hint: WindowHint
                switch await resolveWindowHint(
                    pid: pid, windowTitle: args?["windowTitle"]?.stringValue, windowIndex: args?["windowIndex"]?.intValue
                ) {
                case .hint(let resolved): hint = resolved
                case .failure(let message): return ToolResult.error(message)
                }

                do {
                    let captured = try await WindowCapturer.captureWindow(
                        pid: pid,
                        windowTitle: hint.title,
                        windowOrigin: hint.origin,
                        maxLongestSide: enc.maxLongestSide,
                        format: enc.format,
                        quality: enc.quality
                    )
                    return try WebJS.formatScreenshotResult(
                        data: captured.data,
                        mimeType: captured.mimeType,
                        format: enc.format,
                        outputPath: enc.outputPath,
                        backend: "ax"
                    )
                } catch {
                    return ToolResult.error(await SafariWindows.captureFailureMessage(error, pid: pid))
                }
            }
        ))

        registry.register(.init(
            name: "start_recording",
            description: "Start recording a window to an H.264 .mov file in the background (macOS 15+). Stop with stop_recording.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                ToolSchemas.appAndPID,
                [
                    "windowTitle": .object(["type": .string("string"), "description": .string("Specific window title (optional; default focused window)")]),
                    "maxSeconds": .object(["type": .string("number"), "description": .string("Auto-stop limit in seconds (default 600, max 3600)"), "default": .int(600)]),
                ]
            )),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                guard #available(macOS 15.0, *) else {
                    return ToolResult.error("start_recording requires macOS 15 or later")
                }
                if args?["windowTitle"]?.stringValue == nil, let blocked = await SafariWindows.captureBlocker(pid: pid) {
                    return ToolResult.error(blocked)
                }

                let hint: WindowHint
                switch await resolveWindowHint(
                    pid: pid, windowTitle: args?["windowTitle"]?.stringValue, windowIndex: nil
                ) {
                case .hint(let resolved): hint = resolved
                case .failure(let message): return ToolResult.error(message)
                }

                let maxSeconds = args?["maxSeconds"]?.doubleValue
                do {
                    let url = try await WindowRecorder.shared.start(
                        pid: pid, windowTitle: hint.title, windowOrigin: hint.origin, maxSeconds: maxSeconds
                    )
                    return ToolResult.json(.object([
                        "recording": .bool(true),
                        "path": .string(url.path),
                        "maxSeconds": .double(RecordingLimit.seconds(requested: maxSeconds)),
                    ]))
                } catch {
                    return ToolResult.error(error.localizedDescription)
                }
            }
        ))

        registry.register(.init(
            name: "stop_recording",
            description: "Stop the active window recording and return the finalized .mov path and duration.",
            inputSchema: ToolSchemas.object([:]),
            handler: { _ in
                guard #available(macOS 15.0, *) else {
                    return ToolResult.error("stop_recording requires macOS 15 or later")
                }
                do {
                    let result = try await WindowRecorder.shared.stop()
                    var fields: [String: JSONValue] = [
                        "path": .string(result.path),
                        "seconds": .double((result.seconds * 10).rounded() / 10),
                    ]
                    if let reason = result.autoStopReason { fields["autoStopReason"] = .string(reason) }
                    return ToolResult.json(.object(fields))
                } catch {
                    return ToolResult.error(error.localizedDescription)
                }
            }
        ))

        registry.register(.init(
            name: "screenshot_element",
            description: "Capture a cropped screenshot of a UI element matched by elementId or selector across AX, WebKit, and CDP. Supports outputPath.",
            inputSchema: ToolSchemas.object(SelectorSchema.merged(into: ToolSchemas.merging(
                ToolSchemas.appAndPID,
                ToolSchemas.elementIdProperty,
                ["scope": SelectorSchema.scopeProperty(default: "app")],
                ToolSchemas.captureEncoding
            ))),
            handler: { args in
                let pid = try await (args ?? .object([:])).resolvePID()
                try SearchScope.validate(args)
                let enc = try parseEncodingParams(from: args)
                if let blocked = await SafariWindows.captureBlocker(pid: pid) { return ToolResult.error(blocked) }

                let handleId = args?["elementId"]?.stringValue
                var cached: AXElement?
                if let handleId {
                    switch await HandleRegistry.shared.lookupAX(handleId, expectedPID: pid) {
                    case .live(let el): cached = el
                    case .busy: return InteractionTools.busyHandleError(handleId)
                    case .stale: cached = nil
                    }
                }
                let criteria = AXElementSearchCriteria(from: args, maxResults: 1)
                let resolvedCached = cached

                let lookup = await AXExecutor.app(pid).run { () -> ElementLookup in
                    let appElement = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
                    var element = resolvedCached.flatMap { $0.role != nil ? $0 : nil }
                    if element == nil {
                        if handleId != nil, !criteria.hasAnyMatcher { return .staleHandle }
                        let root = SearchScope.root(pid: pid, args: args, defaultScope: "app")
                        element = AXElementSearch.find(root: root, criteria: criteria).first?.element
                    }
                    guard let element, let frame = element.frame else { return .notFound }

                    let enclosing = element.enclosingWindow()
                        ?? appElement.focusedWindow
                        ?? appElement.windows.first
                    let windowOrigin = enclosing?.position ?? appElement.windows.first?.position ?? .zero

                    let region: CGRect
                    if let windowSize = enclosing?.size {
                        guard let visible = CaptureSizing.localRegion(
                            of: frame, in: CGRect(origin: windowOrigin, size: windowSize)
                        ) else { return .outsideWindow }
                        region = visible
                    } else {
                        region = frame.offsetBy(dx: -windowOrigin.x, dy: -windowOrigin.y)
                    }
                    return .found(region: region, windowOrigin: windowOrigin, windowTitle: enclosing?.title)
                }

                switch lookup {
                case .staleHandle:
                    return InteractionTools.staleHandleError(handleId ?? "?")
                case .notFound:
                    return ToolResult.error("Element not found (\(InteractionTools.describe(args)))")
                case .outsideWindow:
                    return ToolResult.error("The element lies outside its window's visible area (scrolled out of view or clipped), so there is nothing to crop. Scroll it into view first.")
                case .found(let region, let windowOrigin, let windowTitle):
                    do {
                        let captured = try await WindowCapturer.captureRegion(
                            pid: pid,
                            region: region,
                            windowTitle: windowTitle,
                            windowOrigin: windowOrigin,
                            maxLongestSide: enc.maxLongestSide,
                            format: enc.format,
                            quality: enc.quality
                        )
                        return try WebJS.formatScreenshotResult(
                            data: captured.data,
                            mimeType: captured.mimeType,
                            format: enc.format,
                            outputPath: enc.outputPath,
                            backend: "ax"
                        )
                    } catch {
                        return ToolResult.error(error.localizedDescription)
                    }
                }
            }
        ))

        registry.register(.init(
            name: "screenshot_screen",
            description: "Capture a screenshot of a full display (default main display 0). Supports outputPath.",
            inputSchema: ToolSchemas.object(ToolSchemas.merging(
                [
                    "screenIndex": .object(["type": .string("integer"), "description": .string("Display index (default 0)"), "default": .int(0)]),
                ],
                ToolSchemas.captureEncoding
            )),
            handler: { args in
                let screenIndex = args?["screenIndex"]?.intValue ?? 0
                let enc = try parseEncodingParams(from: args)
                do {
                    let captured = try await WindowCapturer.captureScreen(
                        screenIndex: screenIndex,
                        maxLongestSide: enc.maxLongestSide,
                        format: enc.format,
                        quality: enc.quality
                    )
                    return try WebJS.formatScreenshotResult(
                        data: captured.data,
                        mimeType: captured.mimeType,
                        format: enc.format,
                        outputPath: enc.outputPath,
                        backend: "ax"
                    )
                } catch {
                    return ToolResult.error(error.localizedDescription)
                }
            }
        ))
    }

    private enum ElementLookup: Sendable {
        case found(region: CGRect, windowOrigin: CGPoint, windowTitle: String?)
        case notFound
        case staleHandle
        case outsideWindow
    }

    private struct WindowHint: Sendable {
        let title: String?
        let origin: CGPoint?
    }

    private enum WindowHintOutcome {
        case hint(WindowHint)
        case failure(String)
    }

    private static func resolveWindowHint(pid: pid_t, windowTitle: String?, windowIndex: Int?) async -> WindowHintOutcome {
        struct Survey: Sendable {
            let count: Int
            let allMinimized: Bool
            let indexed: WindowHint?
            let focused: WindowHint?
        }
        let survey: Survey = await AXExecutor.app(pid).run {
            let app = AXElement.application(pid: pid, timeout: AXElement.defaultToolTimeout)
            let windows = app.windows
            let allMinimized = !windows.isEmpty && windows.allSatisfy {
                ($0.attribute(kAXMinimizedAttribute) as Bool?) ?? false
            }
            var indexed: WindowHint?
            if let windowIndex, windowIndex >= 0, windowIndex < windows.count {
                indexed = WindowHint(title: windows[windowIndex].title, origin: windows[windowIndex].position)
            }
            let focused = (SafariWindows.agentStandIn(of: app, pid: pid) ?? app.focusedWindow)
                .map { WindowHint(title: $0.title, origin: $0.position) }
            return Survey(count: windows.count, allMinimized: allMinimized, indexed: indexed, focused: focused)
        }

        if survey.allMinimized {
            return .failure("All windows of this app are minimized and cannot be captured. Call restore_window first.")
        }
        if let windowIndex {
            guard let indexed = survey.indexed else {
                return .failure("windowIndex \(windowIndex) is out of range (app has \(survey.count) window(s))")
            }
            return .hint(indexed)
        }
        if let windowTitle, !windowTitle.isEmpty {
            let focusedOrigin = survey.focused?.title == windowTitle ? survey.focused?.origin : nil
            return .hint(WindowHint(title: windowTitle, origin: focusedOrigin))
        }
        return .hint(survey.focused ?? WindowHint(title: nil, origin: nil))
    }
}
