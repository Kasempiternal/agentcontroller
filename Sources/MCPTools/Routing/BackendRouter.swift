import Foundation
import CoreJSON
import MCPServer
import ScreenCapture

/// Dispatches routed calls (CDP, Blender, iOS Simulator, and handle-backed WebKit/CDP/Blender/iOS)
/// onto their specialized backend. Returns nil when the native AX handler should run.
public enum BackendRouter {
    /// Entry point for a live handle already resolved by `TargetResolver`.
    public static func dispatch(name: String, arguments: JSONValue, ref: RoutedRef) async -> JSONValue {
        if case .webkit = ref {
            return await WebKitRouter.handle(name: name, arguments: arguments, ref: ref)
        }
        guard ref.backend.supportedTools.contains(name) else {
            return ToolResult.error(CapabilityRecord.unsupportedMessage(tool: name, backend: ref.backend))
        }
        do {
            return try await perform(name: name, arguments: arguments, ref: ref)
        } catch {
            if backendMayBeGone(error) { await ProbeCache.shared.invalidate(backend: ref.backend) }
            return ToolResult.error(error.localizedDescription)
        }
    }

    /// Entry point for a direct CDP identity already resolved by `TargetResolver`.
    public static func dispatchCDP(name: String, arguments: JSONValue, identity: TargetIdentity) async -> JSONValue {
        guard CapabilityRecord.Backend.cdp.supportedTools.contains(name) else {
            return ToolResult.error(CapabilityRecord.unsupportedMessage(tool: name, backend: .cdp))
        }
        do {
            return try await performCDP(name: name, arguments: arguments, ref: nil, identity: identity)
        } catch {
            if backendMayBeGone(error) { await ProbeCache.shared.invalidate(backend: .cdp) }
            return ToolResult.error(error.localizedDescription)
        }
    }

    /// Probe-based dispatch for native/hybrid targets (attached Chromium by name, Blender, iOS Simulator).
    /// Returns nil when the native AX handler should run unchanged.
    public static func dispatch(
        name: String,
        arguments: JSONValue,
        pageHint: URL? = nil
    ) async -> JSONValue? {
        if let handleId = arguments["elementId"]?.stringValue {
            if let ref = await HandleRegistry.shared.resolve(handleId) {
                return await dispatch(name: name, arguments: arguments, ref: ref)
            }
            if await HandleRegistry.shared.isRetiredRouted(handleId) {
                return ToolResult.error(WebPageDriver.staleHandleMessage(handleId))
            }
        }

        guard CapabilityRecord.routableTools.contains(name) else { return nil }
        if name == "open_url", arguments["headless"]?.boolValue != true { return nil }
        guard let identity = identity(from: arguments, pageHint: pageHint) else { return nil }
        if TargetIdentity.isHardwareUDID(identity.raw) {
            return ToolResult.error(TargetIdentity.hardwareDeviceGuidance(identity.raw))
        }
        let capability = await CapabilityProbe.probe(identity)
        if identity.kind == .url, capability.backend != .cdp {
            return ToolResult.error(capability.askDetail ?? capability.reason)
        }
        if identity.kind == .iosSimulator, capability.backend != .iosSim {
            return ToolResult.error(capability.askDetail ?? capability.reason)
        }
        guard capability.backend != .ax else { return nil }
        let owned = identity.kind == .url || identity.kind == .iosSimulator
        guard capability.handles(tool: name) else {
            guard owned else { return nil }
            return ToolResult.error(CapabilityRecord.unsupportedMessage(tool: name, backend: capability.backend))
        }

        do {
            return try await perform(name: name, arguments: arguments, identity: identity, capability: capability)
        } catch {
            if backendMayBeGone(error) { await ProbeCache.shared.invalidate(backend: capability.backend) }
            if owned || name == "run_app_code" {
                return ToolResult.error(error.localizedDescription)
            }
            return nil
        }
    }

    static func identity(from arguments: JSONValue, pageHint: URL? = nil, attachedPort: UInt16? = nil) -> TargetIdentity? {
        TargetIdentity.from(arguments: arguments)?.routed(
            pageHint: pageHint,
            headless: arguments["headless"]?.boolValue == true,
            attachedPort: attachedPort
        )
    }

    private static func perform(name: String, arguments: JSONValue, ref: RoutedRef) async throws -> JSONValue {
        switch ref {
        case .cdp:
            return try await performCDP(name: name, arguments: arguments, ref: ref, identity: nil)
        case .blender:
            return try await performBlender(name: name, arguments: arguments, ref: ref)
        case .ios:
            return try await performIOS(name: name, arguments: arguments, ref: ref)
        case .webkit:
            return await WebKitRouter.handle(name: name, arguments: arguments, ref: ref)
        }
    }

    private static func perform(
        name: String,
        arguments: JSONValue,
        identity: TargetIdentity,
        capability: CapabilityRecord
    ) async throws -> JSONValue {
        switch capability.backend {
        case .cdp:
            return try await performCDP(name: name, arguments: arguments, ref: nil, identity: identity)
        case .blenderLab, .blenderWS:
            return try await performBlenderTool(name: name, arguments: arguments, capability: capability)
        case .iosSim:
            return try await performIOSTool(name: name, arguments: arguments, capability: capability)
        case .webkit:
            return ToolResult.error("WebKit targets are routed by name before the probe")
        case .ax, .hid:
            return ToolResult.error("Router asked to handle an AX target")
        }
    }

    private static func backendMayBeGone(_ error: Error) -> Bool {
        if error is Refusal || error is CDPError { return false }
        if let tool = error as? ToolError {
            switch tool {
            case .missingParameter, .invalidParameter, .notImplemented, .elementNotFound: return false
            default: return true
            }
        }
        return true
    }

    // MARK: - Web (CDP)

    private static func performCDP(
        name: String,
        arguments: JSONValue,
        ref: RoutedRef?,
        identity: TargetIdentity?
    ) async throws -> JSONValue {
        switch name {
        case "snapshot":
            guard let identity else { throw ToolError.missingParameter("app") }
            let interactive = try SearchScope.parseSnapshotMode(arguments)
            let limit = max(arguments["maxElements"]?.intValue ?? 300, 1)
            let page = try await WebCDPBackend.shared.snapshot(identity: identity, interactiveOnly: interactive)
            let cappedRefs = Array(page.refs.prefix(limit))
            let ids = await HandleRegistry.shared.replace(refs: cappedRefs, scope: .cdp(page.key))
            let elements = CDPAccessibility.compactElements(ids: ids, refs: cappedRefs)
            var fields: [String: JSONValue] = [
                "backend": .string("cdp"),
                "mode": .string(interactive ? "interactive" : "all"),
                "count": .int(elements.count),
                "elements": .array(elements),
            ]
            if let url = page.url { fields["url"] = .string(url) }
            if page.refs.count > cappedRefs.count {
                fields["truncated"] = .bool(true)
                fields["matched"] = .int(page.refs.count)
            }
            if !page.loaded {
                fields["note"] = .string("The page's load event did not fire within \(Int(WebCDPBackend.loadTimeout))s; this is whatever had rendered. Re-snapshot (or wait_for_element) if content looks incomplete.")
            }
            return ToolResult.json(.object(fields))

        case "click", "double_click":
            let double = name == "double_click"
            if let ref {
                try await WebCDPBackend.shared.click(ref: ref, clickCount: double ? 2 : 1)
                return ToolResult.action(success: true, method: double ? "cdp-double-click" : "cdp-click")
            }
            guard let identity else { throw needsElementOrSelector(name, noun: "web page") }
            if let x = arguments["x"]?.doubleValue, let y = arguments["y"]?.doubleValue {
                try await WebCDPBackend.shared.click(identity: identity, point: CDPPoint(x: x, y: y), clickCount: double ? 2 : 1)
                return ToolResult.action(success: true, method: double ? "cdp-coord-double-click" : "cdp-coord-click")
            }
            let resolved = try await resolveCDPSelector(identity: identity, arguments: arguments, tool: name)
            try await WebCDPBackend.shared.click(ref: resolved, clickCount: double ? 2 : 1)
            return ToolResult.action(success: true, method: double ? "cdp-double-click" : "cdp-click")

        case "type_text":
            guard let text = arguments["text"]?.stringValue else { throw ToolError.missingParameter("text") }
            let append = arguments["append"]?.boolValue == true
            let targetRef: RoutedRef
            if let ref {
                targetRef = ref
            } else if let identity {
                targetRef = try await resolveCDPSelector(identity: identity, arguments: arguments, tool: name)
            } else {
                throw needsElementOrSelector(name, noun: "web page")
            }
            try await WebCDPBackend.shared.typeText(ref: targetRef, text: text, append: append)
            return ToolResult.action(success: true, method: "cdp-type")

        case "read_text":
            let targetRef: RoutedRef
            if let ref {
                targetRef = ref
            } else if let identity {
                targetRef = try await resolveCDPSelector(identity: identity, arguments: arguments, tool: name)
            } else {
                throw needsElementOrSelector(name, noun: "web page")
            }
            let text = try await WebCDPBackend.shared.readText(ref: targetRef)
            return ToolResult.json(.object(["text": .string(text), "backend": .string("cdp")]))

        case "read_all_text":
            if let ref {
                let text = try await WebCDPBackend.shared.readText(ref: ref)
                return WebJS.formatReadAllText(rawText: text, backend: "cdp", maxResults: arguments["maxResults"]?.intValue)
            }
            guard let identity else { throw ToolError.missingParameter("app") }
            let text = try await WebCDPBackend.shared.readAllText(identity: identity)
            return WebJS.formatReadAllText(rawText: text, backend: "cdp", maxResults: arguments["maxResults"]?.intValue)

        case "scroll":
            guard let deltaY = arguments["deltaY"]?.doubleValue else { throw ToolError.missingParameter("deltaY") }
            let deltaX = arguments["deltaX"]?.doubleValue ?? 0
            if let ref {
                let pos = try await WebCDPBackend.shared.scroll(
                    identity: TargetIdentity(raw: "cdp"),
                    deltaX: deltaX,
                    deltaY: deltaY,
                    ref: ref
                )
                return ToolResult.json(.object(["backend": .string("cdp"), "scrollX": .double(pos.x), "scrollY": .double(pos.y)]))
            }
            guard let identity else { throw ToolError.missingParameter("app") }
            let selector = try WebSelector.parse(arguments)
            let resolvedRef: RoutedRef? = selector.isEmpty
                ? nil
                : try await WebCDPBackend.shared.resolveSelector(identity: identity, selector: selector, timeout: 0)
            let pos = try await WebCDPBackend.shared.scroll(identity: identity, deltaX: deltaX, deltaY: deltaY, ref: resolvedRef)
            return ToolResult.json(.object(["backend": .string("cdp"), "scrollX": .double(pos.x), "scrollY": .double(pos.y)]))

        case "assert_value":
            return try await performCDPAssertValue(arguments: arguments, ref: ref, identity: identity)

        case "screenshot_element":
            let targetRef: RoutedRef
            if let ref {
                targetRef = ref
            } else if let identity {
                targetRef = try await resolveCDPSelector(identity: identity, arguments: arguments, tool: name)
            } else {
                throw needsElementOrSelector(name, noun: "web page")
            }
            let image = try await WebCDPBackend.shared.screenshotElementImage(ref: targetRef)
            let encoding = try CaptureTools.parseEncodingParams(from: arguments)
            let encoded = try ImageEncoder.encode(
                image,
                maxLongestSide: encoding.maxLongestSide,
                format: encoding.format,
                quality: encoding.quality
            )
            return try WebJS.formatScreenshotResult(
                data: encoded.data,
                mimeType: encoded.mimeType,
                format: encoding.format,
                outputPath: encoding.outputPath,
                backend: "cdp"
            )

        case "screenshot_window", "screenshot_screen":
            guard let identity else {
                throw Refusal(message: "\(name) needs app/url; for an element screenshot use screenshot_element.")
            }
            let fullPage = arguments["fullPage"]?.boolValue == true
            let image = try await WebCDPBackend.shared.screenshotImage(identity: identity, fullPage: fullPage)
            let encoding = try CaptureTools.parseEncodingParams(from: arguments)
            let encoded = try ImageEncoder.encode(
                image,
                maxLongestSide: encoding.maxLongestSide,
                format: encoding.format,
                quality: encoding.quality
            )
            return try WebJS.formatScreenshotResult(
                data: encoded.data,
                mimeType: encoded.mimeType,
                format: encoding.format,
                outputPath: encoding.outputPath,
                backend: "cdp"
            )

        case "open_url":
            guard let identity else { throw ToolError.missingParameter("url") }
            let session = try await WebCDPBackend.shared.openURL(identity: identity)
            var fields: [String: JSONValue] = [
                "backend": .string("cdp"),
                "url": .string(identity.raw),
                "pageURL": .string(session.browserURL),
                "loaded": .bool(session.loaded),
            ]
            if identity.attachedPort != nil {
                fields["tab"] = .string("background")
                fields["note"] = .string("Opened in a background tab of the user's Chrome: their window, tab and focus did not change. Drive it with app:\"chrome\" (it follows this page) or the same url.")
            }
            if !session.loaded {
                fields["note"] = .string("Load event not seen within \(Int(WebCDPBackend.loadTimeout))s.")
            }
            return ToolResult.json(.object(fields))

        case "run_app_code":
            guard let identity else { throw ToolError.missingParameter("app") }
            guard let code = arguments["code"]?.stringValue else { throw ToolError.missingParameter("code") }
            // Check consent before launching or navigating Chromium whenever a target URL or
            // existing session URL is already known, so unconsented calls have zero side effects.
            let preflightURL: String?
            if let explicit = identity.url?.absoluteString ?? identity.pageHint?.absoluteString {
                preflightURL = explicit
            } else {
                preflightURL = await WebCDPBackend.shared.existingSessionURL(identity: identity)
            }
            if let preflightURL {
                try CodeExecConsent.shared.require(
                    backend: "cdp",
                    urlString: preflightURL,
                    arguments: arguments,
                    detail: "JavaScript inside the page"
                )
            }
            // Re-verify consent against the live page origin (catches cross-origin redirects and
            // bare browser calls where the tab's URL had not been read yet; fails closed on error).
            let liveURL = try await WebCDPBackend.shared.currentPageURL(identity: identity)
            try CodeExecConsent.shared.require(
                backend: "cdp",
                urlString: liveURL,
                arguments: arguments,
                detail: "JavaScript inside the page"
            )
            return try await WebPageDriver.evaluateCode(code: code, arguments: arguments, backend: "cdp") { asStatements in
                try await WebCDPBackend.shared.evaluateWrapped(identity: identity, code: code, asStatements: asStatements)
            }

        case "assert_visible", "assert_not_visible", "wait_for_element", "find_elements":
            guard let identity else {
                throw Refusal(message: "\(name) takes a selector (labelContains, role, identifier ...) with app or url, not an elementId.")
            }
            return try await performCDPQuery(name: name, arguments: arguments, identity: identity)

        default:
            throw Refusal(message: CapabilityRecord.unsupportedMessage(tool: name, backend: .cdp))
        }
    }

    private static func resolveCDPSelector(
        identity: TargetIdentity,
        arguments: JSONValue,
        tool: String
    ) async throws -> RoutedRef {
        let selector = try WebSelector.parse(arguments)
        guard !selector.isEmpty else {
            throw needsElementOrSelector(tool, noun: "web page")
        }
        let timeout = min(max(arguments["timeout"]?.doubleValue ?? 0, 0), 60)
        return try await WebCDPBackend.shared.resolveSelector(identity: identity, selector: selector, timeout: timeout)
    }

    private static func performCDPAssertValue(
        arguments: JSONValue,
        ref: RoutedRef?,
        identity: TargetIdentity?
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
            let targetRef: RoutedRef
            if let ref {
                targetRef = ref
            } else if let identity {
                let outcome = try await WebCDPBackend.shared.query(
                    identity: identity,
                    selector: selector,
                    expect: .present,
                    timeout: 0,
                    pollInterval: 0.1
                )
                guard outcome.satisfied, let first = outcome.matched.first else {
                    return (Tick(observed: nil, failures: ["element not found (\(selector.summary))"]), false)
                }
                targetRef = outcome.refs[first]
            } else {
                throw ToolError.missingParameter("app or elementId")
            }
            let observed = try await WebCDPBackend.shared.readState(ref: targetRef)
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
            "backend": .string("cdp"),
        ]
        if let checked = observed.checked { fields["checked"] = .bool(checked) }
        return ToolResult.json(.object(fields))
    }

    private static func performCDPQuery(name: String, arguments: JSONValue, identity: TargetIdentity) async throws -> JSONValue {
        let selector = try WebSelector.parse(arguments)
        if selector.isEmpty && name != "find_elements" {
            throw ToolError.invalidParameter("\(name) needs a selector: role, identifier, title, titleContains, description, descriptionContains or labelContains")
        }
        let defaultTimeout: Double = name == "wait_for_element" ? 10 : name == "find_elements" ? 0 : 7
        let timeout = min(max(arguments["timeout"]?.doubleValue ?? defaultTimeout, 0), 300)
        let pollInterval = max(arguments["pollInterval"]?.doubleValue ?? 0.5, 0.1)
        let outcome = try await WebCDPBackend.shared.query(
            identity: identity,
            selector: selector,
            expect: name == "assert_not_visible" ? .absent : .present,
            timeout: timeout,
            pollInterval: pollInterval
        )
        let backend = JSONValue.string("cdp")
        let elapsed = JSONValue.double(outcome.elapsed)

        switch name {
        case "assert_not_visible":
            guard outcome.satisfied else {
                return ToolResult.error("assert_not_visible FAILED: element matching \(selector.summary) was still present after \(timeout)s")
            }
            return ToolResult.json(.object(["passed": .bool(true), "elapsed": elapsed, "backend": backend]))

        case "assert_visible", "wait_for_element":
            guard outcome.satisfied, let first = outcome.matched.first else {
                if name == "assert_visible" {
                    return ToolResult.error("assert_visible FAILED: no element matched \(selector.summary) within \(timeout)s")
                }
                return ToolResult.json(.object([
                    "found": .bool(false),
                    "elapsed": elapsed,
                    "message": .string("Element not found within \(timeout)s timeout"),
                    "backend": backend,
                ]))
            }
            let ids = await HandleRegistry.shared.replace(refs: outcome.refs, scope: .cdp(outcome.key))
            var fields: [String: JSONValue] = [
                name == "assert_visible" ? "passed" : "found": .bool(true),
                "id": .string(ids[first]),
                "elapsed": elapsed,
                "backend": backend,
            ]
            if case .cdp(_, _, _, let role, let label) = outcome.refs[first] {
                fields["role"] = .string(role)
                if !label.isEmpty { fields["label"] = .string(label) }
            }
            return ToolResult.json(.object(fields))

        default:
            let ids = await HandleRegistry.shared.replace(refs: outcome.refs, scope: .cdp(outcome.key))
            let limit = max(arguments["maxResults"]?.intValue ?? 20, 0)
            let shown = Array(outcome.matched.prefix(limit))
            let elements = CDPAccessibility.compactElements(ids: shown.map { ids[$0] }, refs: shown.map { outcome.refs[$0] })
            return ToolResult.json(.object([
                "backend": backend,
                "count": .int(outcome.matched.count),
                "elements": .array(elements),
            ]))
        }
    }

    // MARK: - Blender

    /// Encodes a Swift string as a safe JSON string literal for Python `json.loads(...)`,
    /// immune to quotes, backslashes, newlines, or control characters in Blender object names.
    static func pythonJSONLiteral(_ value: String) throws -> String {
        let data = try JSONEncoder().encode(value)
        guard let literal = String(data: data, encoding: .utf8) else {
            throw ToolError.actionFailed("Failed to encode Blender object name as UTF-8 JSON")
        }
        return literal
    }

    private static func performBlender(name: String, arguments: JSONValue, ref: RoutedRef) async throws -> JSONValue {
        guard case .blender(let objectName, _, let endpoint) = ref else {
            throw ToolError.actionFailed("Not a Blender element")
        }
        switch name {
        case "click":
            try CodeExecConsent.shared.require(backend: "bpy", urlString: nil, arguments: arguments, detail: "Python inside Blender")
            // Double-encoded so Python parses a raw string literal safely through json.loads.
            let encoded = try pythonJSONLiteral(try pythonJSONLiteral(objectName))
            let code = """
            import json, bpy
            _name = json.loads(\(encoded))
            obj = bpy.data.objects.get(_name)
            result = {'selected': False}
            if obj:
                bpy.context.view_layer.objects.active = obj
                obj.select_set(True)
                result = {'selected': True, 'name': obj.name}
            """
            let result = try await BlenderBackend.execute(endpoint: endpoint, code: code)
            return ToolResult.json(.object(["backend": .string(endpoint.kind.rawValue), "result": result, "method": .string("bpy-select")]))
        default:
            throw Refusal(message: CapabilityRecord.unsupportedMessage(tool: name, backend: endpoint.kind))
        }
    }

    private static func performBlenderTool(
        name: String,
        arguments: JSONValue,
        capability: CapabilityRecord
    ) async throws -> JSONValue {
        guard let endpoint = BlenderEndpoint(record: capability) else {
            throw ToolError.actionFailed(capability.askDetail ?? "Blender socket unavailable")
        }
        switch name {
        case "snapshot":
            let refs = try await BlenderBackend.sceneSnapshot(endpoint: endpoint)
            let ids = await HandleRegistry.shared.replace(refs: refs, scope: .blender(endpoint.address))
            let elements: [JSONValue] = zip(ids, refs).map { id, ref in
                guard case .blender(let objectName, let kind, _) = ref else {
                    return .object(["id": .string(id)])
                }
                return .object([
                    "id": .string(id),
                    "role": .string(kind),
                    "label": .string(objectName),
                    "enabled": .bool(true),
                ])
            }
            return ToolResult.json(.object([
                "backend": .string(endpoint.kind.rawValue),
                "count": .int(elements.count),
                "elements": .array(elements),
                "note": .string("Scene objects from bpy. Use run_app_code for mutations; AX still handles Preferences/menus if you snapshot the Blender window chrome via a non-blender identity."),
            ]))
        case "run_app_code":
            guard let code = arguments["code"]?.stringValue else { throw ToolError.missingParameter("code") }
            try CodeExecConsent.shared.require(backend: "bpy", urlString: nil, arguments: arguments, detail: "Python inside Blender")
            let result = try await BlenderBackend.execute(endpoint: endpoint, code: code)
            return try WebJS.formatCodeResult(backend: endpoint.kind.rawValue, value: result, arguments: arguments)
        case "click":
            throw needsElementId(name, noun: "Blender scene")
        default:
            throw Refusal(message: CapabilityRecord.unsupportedMessage(tool: name, backend: endpoint.kind))
        }
    }

    // MARK: - iOS simulator

    private static func performIOS(name: String, arguments: JSONValue, ref: RoutedRef) async throws -> JSONValue {
        switch name {
        case "click":
            try await IOSSimBackend.shared.tap(ref: ref)
            return ToolResult.action(success: true, method: "idb-tap")
        case "type_text":
            guard let text = arguments["text"]?.stringValue else { throw ToolError.missingParameter("text") }
            try await IOSSimBackend.shared.typeText(ref: ref, text: text)
            return ToolResult.action(success: true, method: "idb-tap-text")
        default:
            throw Refusal(message: CapabilityRecord.unsupportedMessage(tool: name, backend: .iosSim))
        }
    }

    private static func performIOSTool(
        name: String,
        arguments: JSONValue,
        capability: CapabilityRecord
    ) async throws -> JSONValue {
        guard let udid = capability.resolvedUDID else {
            throw ToolError.actionFailed("The simulator UDID was not resolved; call inspect_capabilities.")
        }
        switch name {
        case "snapshot":
            let refs = try await IOSSimBackend.shared.snapshot(udid: udid)
            let ids = await HandleRegistry.shared.replace(refs: refs, scope: .ios(udid))
            let elements: [JSONValue] = zip(ids, refs).map { id, ref in
                guard case .ios(_, let identifier, let role, let label, let x, let y, let w, let h) = ref else {
                    return .object(["id": .string(id)])
                }
                var fields: [String: JSONValue] = [
                    "id": .string(id),
                    "role": .string(role),
                    "enabled": .bool(true),
                    "frame": .object([
                        "x": .double(x), "y": .double(y),
                        "w": .double(w), "h": .double(h),
                    ]),
                ]
                if !label.isEmpty { fields["label"] = .string(label) }
                if !identifier.isEmpty { fields["identifier"] = .string(identifier) }
                return .object(fields)
            }
            return ToolResult.json(.object([
                "backend": .string("ios-sim"),
                "udid": .string(udid),
                "count": .int(elements.count),
                "elements": .array(elements),
            ]))
        case "click", "type_text":
            throw needsElementId(name, noun: "simulator screen")
        default:
            throw Refusal(message: CapabilityRecord.unsupportedMessage(tool: name, backend: .iosSim))
        }
    }

    // MARK: - Shared

    private static func needsElementId(_ tool: String, noun: String) -> Refusal {
        Refusal(message: "\(tool) on a \(noun) needs an elementId; call snapshot first and pass one of its IDs.")
    }

    private static func needsElementOrSelector(_ tool: String, noun: String) -> Refusal {
        Refusal(message: "\(tool) on a \(noun) needs an elementId or a selector (labelContains, role, identifier, title, description).")
    }
}
