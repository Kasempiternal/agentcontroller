import Foundation
import ScreenCaptureKit
import AppKit

public struct WindowCapturer {
    /// Default agent-friendly cap: 1280px longest side keeps base64 payloads lean while
    /// preserving UI legibility. Callers may override with `maxLongestSide`.
    public static let defaultMaxLongestSide = 1280
    public static let defaultQuality: CGFloat = 0.75

    /// `scale` overrides the pixels-per-point factor; nil uses the display's backing
    /// scale, reduced as needed so the output lands at `maxLongestSide` without a CPU
    /// resample (see `CaptureSizing`).
    public static func captureWindow(
        pid: pid_t,
        windowTitle: String? = nil,
        windowOrigin: CGPoint? = nil,
        scale: CGFloat? = nil,
        maxLongestSide: Int? = defaultMaxLongestSide,
        format: ImageFormat = .jpeg,
        quality: CGFloat = defaultQuality
    ) async throws -> (data: Data, mimeType: String) {
        try await ShareableContentCache.shared.withContent { content, isFresh in
            let window = try resolveWindow(
                in: content, isFresh: isFresh, pid: pid, windowTitle: windowTitle, windowOrigin: windowOrigin
            )
            return try await captureImage(
                filter: SCContentFilter(desktopIndependentWindow: window),
                points: window.frame.size,
                sourceRect: nil,
                scale: scale,
                maxLongestSide: maxLongestSide,
                format: format,
                quality: quality,
                windowContext: (title: window.title ?? "", onScreen: window.isOnScreen)
            )
        }
    }

    // Note: `SCContentFilter(display:including:[window])` returns a blank white frame for
    // windows whose backing surface was dropped, so surfaceUnavailable errors must stay honest.

    public static func captureScreen(
        screenIndex: Int = 0,
        scale: CGFloat? = nil,
        maxLongestSide: Int? = defaultMaxLongestSide,
        format: ImageFormat = .jpeg,
        quality: CGFloat = defaultQuality
    ) async throws -> (data: Data, mimeType: String) {
        try await ShareableContentCache.shared.withContent { content, _ in
            guard content.displays.indices.contains(screenIndex) else {
                throw CaptureError.displayNotFound
            }

            let display = content.displays[screenIndex]
            return try await captureImage(
                filter: SCContentFilter(display: display, excludingWindows: []),
                points: CGSize(width: display.width, height: display.height),
                sourceRect: nil,
                scale: scale,
                maxLongestSide: maxLongestSide,
                format: format,
                quality: quality,
                windowContext: nil
            )
        }
    }

    /// Captures a sub-rect of a *specific* window. `region` is in that window's local
    /// coordinate space (top-left origin).
    public static func captureRegion(
        pid: pid_t,
        region: CGRect,
        scale: CGFloat? = nil,
        windowID: CGWindowID? = nil,
        windowTitle: String? = nil,
        windowOrigin: CGPoint? = nil,
        maxLongestSide: Int? = defaultMaxLongestSide,
        format: ImageFormat = .jpeg,
        quality: CGFloat = defaultQuality
    ) async throws -> (data: Data, mimeType: String) {
        guard region.width > 0, region.height > 0 else { throw CaptureError.emptyRegion }

        return try await ShareableContentCache.shared.withContent { content, isFresh in
            let window = try resolveWindow(
                in: content, isFresh: isFresh, pid: pid,
                windowID: windowID, windowTitle: windowTitle, windowOrigin: windowOrigin
            )
            return try await captureImage(
                filter: SCContentFilter(desktopIndependentWindow: window),
                points: region.size,
                sourceRect: region,
                scale: scale,
                maxLongestSide: maxLongestSide,
                format: format,
                quality: quality,
                windowContext: (title: window.title ?? "", onScreen: window.isOnScreen)
            )
        }
    }

    /// Unified capture + encode path shared by window, region, and screen captures so every
    /// path applies `scalesToFit`, `.best` resolution, and consistent error classification.
    private static func captureImage(
        filter: SCContentFilter,
        points: CGSize,
        sourceRect: CGRect?,
        scale: CGFloat?,
        maxLongestSide: Int?,
        format: ImageFormat,
        quality: CGFloat,
        windowContext: (title: String, onScreen: Bool)?
    ) async throws -> (data: Data, mimeType: String) {
        let size = CaptureSizing.pixelSize(
            points: points,
            backingScale: scale ?? CGFloat(filter.pointPixelScale),
            maxLongestSide: maxLongestSide
        )
        let config = SCStreamConfiguration()
        config.scalesToFit = true
        config.width = size.width
        config.height = size.height
        if let sourceRect { config.sourceRect = sourceRect }
        config.showsCursor = false
        config.captureResolution = .best

        let image: CGImage
        do {
            image = try await capture(filter, config)
        } catch CaptureError.permissionDenied {
            throw CaptureError.permissionDenied
        } catch {
            if let windowContext {
                throw CaptureError.surfaceUnavailable(
                    title: windowContext.title,
                    onScreen: windowContext.onScreen,
                    underlying: error.localizedDescription
                )
            }
            throw error
        }
        return try ImageEncoder.encode(image, maxLongestSide: maxLongestSide, format: format, quality: quality)
    }

    /// One place that turns SCK's "user declined" into `.permissionDenied`, so a missing
    /// Screen Recording grant reads the same from every capture path.
    private static func capture(_ filter: SCContentFilter, _ config: SCStreamConfiguration) async throws -> CGImage {
        do {
            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        } catch {
            throw CaptureError.classify(error)
        }
    }

    /// Resolves the SCWindow the hints describe among `pid`'s windows. On a cached
    /// listing a non-exact pick counts as a miss: the origin AX measured matches no
    /// listed window, so the window has moved or opened since the listing was taken and
    /// `withContent` should retry on a fresh one rather than capture the wrong window.
    static func resolveWindow(
        in content: SCShareableContent,
        isFresh: Bool,
        pid: pid_t,
        windowID: CGWindowID? = nil,
        windowTitle: String?,
        windowOrigin: CGPoint?
    ) throws -> SCWindow {
        let owned = content.windows.filter { $0.owningApplication?.processID == pid }
        guard let pick = WindowPicker.pick(
                  from: owned.map(WindowCandidate.init),
                  windowID: windowID, title: windowTitle, origin: windowOrigin
              ),
              isFresh || pick.isExact,
              let window = owned.first(where: { $0.windowID == pick.window.id })
        else { throw CaptureError.windowNotFound }
        return window
    }
}

public enum CaptureError: Error, LocalizedError {
    case windowNotFound
    case displayNotFound
    case emptyRegion
    case encodingFailed
    /// Screen Recording is not granted. Raised from every capture path, not only the
    /// window one, so the caller sees the same instruction whichever tool they used.
    case permissionDenied
    /// The window was found but ScreenCaptureKit could not read it. Raw SCKit reports
    /// this as "Failed to start stream due to audio/video capture failure", which reads
    /// like a broken permission or a broken machine and sends the caller off checking
    /// both. It is neither: some apps release their window's backing surface while the
    /// window is off-screen, leaving nothing to capture. Reproduced with Safari while its
    /// Space was inactive, in a standalone process, with screen recording granted — and
    /// TextEdit in the identical state captured fine, so it is per-app behaviour.
    case surfaceUnavailable(title: String, onScreen: Bool, underlying: String)

    public var errorDescription: String? {
        switch self {
        case .windowNotFound: return "Window not found. Is the app running and visible?"
        case .displayNotFound: return "Display not found"
        case .emptyRegion: return "The region to capture has no area (zero width or height)"
        case .encodingFailed: return "The screenshot was captured but could not be encoded as an image"
        case .permissionDenied: return "Screen Recording permission is not granted to AgentController. Open System Settings > Privacy & Security > Screen Recording, enable AgentController, then quit and reopen it (macOS applies a new Screen Recording grant only to processes started afterwards). check_permissions reports the current state."
        case .surfaceUnavailable(let title, let onScreen, let underlying):
            let which = title.isEmpty ? "The window" : "Window '\(title)'"
            let where_ = onScreen
                ? "It IS on screen, so this is unusual — retry once; if it persists the app is refusing capture."
                : "It is currently OFF SCREEN (another Space, or fully hidden), and some apps drop their window's backing surface in that state, leaving nothing to read. Browsers and GPU-composited apps do it most reliably (confirmed with Safari and Ghostty); TextEdit in the identical state captures fine, so it is per-app behaviour rather than a rule about off-screen windows."
            return "\(which) exists but has no capturable content. \(where_) This is not a permissions problem: check_permissions still reports screenRecording, and screenshot_screen still works. Workarounds: screenshot_screen if the window is visible on the current Space, unhide_app/restore_window if it is hidden or minimized, or read the UI with snapshot/read_all_text instead of pixels. (Underlying: \(underlying))"
        }
    }
}

extension CaptureError {
    /// ScreenCaptureKit reports a missing Screen Recording grant as
    /// `SCStreamError.userDeclined` (-3801), from `SCShareableContent` and from every
    /// capture call alike. Anything else passes through untouched.
    static func classify(_ error: Error) -> Error {
        let nsError = error as NSError
        if nsError.domain == SCStreamErrorDomain, nsError.code == SCStreamError.Code.userDeclined.rawValue {
            return CaptureError.permissionDenied
        }
        return error
    }
}
