import CoreGraphics
import Foundation
import ImageIO
import AccessibilityEngine
import CoreJSON
import ScreenCapture

/// Shared JavaScript execution, DOM payload formatting, selector matching, and screenshot
/// output helpers shared across `WebKitBackend`, `WebCDPBackend`, `WebPageDriver`, and `CaptureTools`.
enum WebJS {
    static let defaultMaxOutputBytes = 32_768
    static let defaultMaxLongestSide = 1280
    static let defaultJPEGQuality: CGFloat = 0.75

    // MARK: - Async JS evaluation wrapper (CSP-safe: zero eval / new Function)

    /// Heuristic: returns true when `code` looks like a statement block (`return`, `;`, declarations,
    /// control flow) rather than a single expression.
    static func looksLikeStatements(_ code: String) -> Bool {
        let trimmed = code.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return false }
        let prefixes = [
            "return ", "return;", "return\n", "const ", "let ", "var ",
            "for ", "for(", "if ", "if(", "while ", "while(", "try ", "try{",
            "switch ", "switch(", "function ", "async function ", "class ", "throw ",
        ]
        if prefixes.contains(where: { trimmed.hasPrefix($0) }) { return true }
        if trimmed.contains("\n") && (trimmed.contains("return ") || trimmed.contains("return;") || trimmed.contains(";")) {
            return true
        }
        return trimmed.contains(";")
    }

    /// Build a self-contained async function body (for `WKWebView.callAsyncJavaScript` or
    /// wrapped in `(async () => { ... })()` for CDP `Runtime.evaluate`) that:
    /// - Supports both `return ...` statements and bare expressions (via `asStatements`).
    /// - Supports top-level `await`.
    /// - Catches every runtime error and returns `{ok:false, error:{name, message, stack, line, column}}`.
    /// - Safely serializes the return value (handling `undefined`, `BigInt`, circular objects).
    static func asyncBody(for code: String, asStatements: Bool) -> String {
        let inner: String
        if asStatements {
            inner = "const __value = await (async () => {\n\(code)\n})();"
        } else {
            inner = "const __value = await (async () => (\n\(code)\n))();"
        }
        return """
        const __safeJSON = (v) => {
          const seen = new WeakSet();
          return JSON.stringify(v === undefined ? null : v, (_k, val) => {
            if (typeof val === 'bigint') return val.toString();
            if (typeof val === 'object' && val !== null) {
              if (seen.has(val)) return '[Circular]';
              seen.add(val);
            }
            return val;
          });
        };
        try {
          \(inner)
          return __safeJSON({ ok: true, value: __value === undefined ? null : __value });
        } catch (__err) {
          const __e = __err && typeof __err === 'object' ? __err : { message: String(__err) };
          return __safeJSON({
            ok: false,
            error: {
              name: typeof __e.name === 'string' ? __e.name : 'Error',
              message: typeof __e.message === 'string' ? __e.message : String(__err),
              stack: typeof __e.stack === 'string' ? __e.stack : null,
              line: typeof __e.line === 'number' ? __e.line : (typeof __e.lineNumber === 'number' ? __e.lineNumber : null),
              column: typeof __e.column === 'number' ? __e.column : (typeof __e.columnNumber === 'number' ? __e.columnNumber : null)
            }
          });
        }
        """
    }

    /// CDP `Runtime.evaluate` expression wrapping `asyncBody`.
    static func cdpExpression(for code: String, asStatements: Bool) -> String {
        "(async () => {\n\(asyncBody(for: code, asStatements: asStatements))\n})()"
    }

    /// Decode the `{ok, value}` / `{ok:false, error}` envelope returned by `asyncBody`.
    static func unwrapEnvelope(_ envelope: JSONValue) throws -> JSONValue {
        guard let ok = envelope["ok"]?.boolValue else { return envelope }
        if ok {
            return envelope["value"] ?? .null
        }
        let err = envelope["error"]
        let name = err?["name"]?.stringValue ?? "Error"
        let message = err?["message"]?.stringValue ?? "JavaScript exception"
        var parts = ["JavaScript \(name): \(message)"]
        if let line = err?["line"]?.intValue {
            if let col = err?["column"]?.intValue {
                parts[0] += " (line \(line), column \(col))"
            } else {
                parts[0] += " (line \(line))"
            }
        }
        if let stack = err?["stack"]?.stringValue, !stack.isEmpty {
            let trimmedStack = stack.split(separator: "\n").prefix(8).joined(separator: "\n")
            if !trimmedStack.contains(message) {
                parts.append(trimmedStack)
            } else if trimmedStack.count > message.count + 4 {
                parts = [trimmedStack]
            }
        }
        throw CDPError.javascript(parts.joined(separator: "\n"))
    }

    /// Extract rich exception detail from a `WKErrorDomain` NSError when `callAsyncJavaScript`
    /// fails at compile/parse time (before the inner `try/catch` runs).
    static func formatWebKitError(_ error: Error) -> String {
        let nsError = error as NSError
        var parts: [String] = []
        if let msg = nsError.userInfo["WKJavaScriptExceptionMessage"] as? String, !msg.isEmpty {
            parts.append("JavaScript exception: \(msg)")
        } else {
            parts.append(nsError.localizedDescription)
        }
        if let line = nsError.userInfo["WKJavaScriptExceptionLineNumber"] as? Int {
            if let col = nsError.userInfo["WKJavaScriptExceptionColumnNumber"] as? Int {
                parts[0] += " (line \(line), column \(col))"
            } else {
                parts[0] += " (line \(line))"
            }
        }
        if let src = nsError.userInfo["WKJavaScriptExceptionSourceURL"] as? URL {
            parts.append("source: \(src.absoluteString)")
        }
        return parts.joined(separator: " ")
    }

    /// Format a `run_app_code` result with `maxOutputBytes` capping and optional `outputPath` spill.
    static func formatCodeResult(
        backend: String,
        value: JSONValue,
        arguments: JSONValue
    ) throws -> JSONValue {
        let maxBytes = max(arguments["maxOutputBytes"]?.intValue ?? defaultMaxOutputBytes, 256)
        let outputPath = arguments["outputPath"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(value)

        if let outputPath, !outputPath.isEmpty {
            let expanded = (outputPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoded.write(to: url, options: .atomic)
            var fields: [String: JSONValue] = [
                "backend": .string(backend),
                "path": .string(url.path),
                "bytes": .int(encoded.count),
                "truncated": .bool(false),
            ]
            if encoded.count <= maxBytes {
                fields["result"] = value
            }
            return ToolResult.json(.object(fields))
        }

        if encoded.count <= maxBytes {
            return ToolResult.json(.object([
                "backend": .string(backend),
                "result": value,
            ]))
        }

        let previewLimit = max(maxBytes - 512, 256)
        let previewString = String(decoding: encoded.prefix(previewLimit), as: UTF8.self)
        return ToolResult.json(.object([
            "backend": .string(backend),
            "result": .string(previewString),
            "truncated": .bool(true),
            "totalBytes": .int(encoded.count),
            "maxOutputBytes": .int(maxBytes),
            "hint": .string("Output exceeded \(maxBytes) bytes (\(encoded.count) bytes total). Pass outputPath to write the full JSON to disk, raise maxOutputBytes, or narrow the script's return value."),
        ]))
    }

    // MARK: - Unified read_all_text payload

    /// Unified `{text, items, count, backend}` shape mandated by ADR-001 across AX, WebKit, and CDP.
    static func formatReadAllText(items: [String], backend: String) -> JSONValue {
        let cleaned = items.filter { !$0.isEmpty }
        return ToolResult.json(.object([
            "text": .string(cleaned.joined(separator: "\n")),
            "items": .array(cleaned.map { .string($0) }),
            "count": .int(cleaned.count),
            "backend": .string(backend),
        ]))
    }

    static func formatReadAllText(rawText: String, backend: String, maxResults: Int? = nil) -> JSONValue {
        var lines = rawText
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if let maxResults, maxResults >= 0, lines.count > maxResults {
            lines = Array(lines.prefix(maxResults))
        }
        return formatReadAllText(items: lines, backend: backend)
    }

    // MARK: - Unified screenshot output (inline base64 vs outputPath)

    /// Write encoded image to `outputPath` (returning metadata without base64) or return an MCP
    /// image content block, attaching any notices.
    static func formatScreenshotResult(
        data: Data,
        mimeType: String,
        format: ImageFormat,
        outputPath: String?,
        backend: String? = nil,
        notices: [String] = []
    ) throws -> JSONValue {
        var result: JSONValue
        if let outputPath, !outputPath.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let expanded = (outputPath as NSString).expandingTildeInPath
            let url = URL(fileURLWithPath: expanded)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
            let dims = imageDimensions(of: data)
            var fields: [String: JSONValue] = [
                "path": .string(url.path),
                "width": .int(dims.width),
                "height": .int(dims.height),
                "bytes": .int(data.count),
                "format": .string(format == .png ? "png" : "jpeg"),
            ]
            if let backend { fields["backend"] = .string(backend) }
            result = ToolResult.json(.object(fields))
        } else {
            result = ToolResult.image(base64: data.base64EncodedString(), mimeType: mimeType)
        }
        for notice in notices {
            result = ToolResult.appendingNotice(notice, to: result)
        }
        return result
    }

    static func imageDimensions(of data: Data) -> (width: Int, height: Int) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return (0, 0)
        }
        return (w, h)
    }

    // MARK: - Shared DOM snippets (used by CDP `Runtime.callFunctionOn` and WebKit)

    /// Shared JS expression reading `.value` for form controls (`INPUT`, `TEXTAREA`, `SELECT`)
    /// and visible text for all other elements (avoids `<button>.value === ""` and `<li>.value === 0`).
    static func readElementValueExpr(_ target: String) -> String {
        "(((\(target).tagName === 'INPUT' || \(target).tagName === 'TEXTAREA' || \(target).tagName === 'SELECT') && \(target).value !== undefined && \(target).value !== null) ? String(\(target).value) : (\(target).innerText || \(target).textContent || ''))"
    }

    static let readElementFunction = """
    function() {
      return \(readElementValueExpr("this"));
    }
    """

    static let readElementStateFunction = """
    function() {
      const value = \(readElementValueExpr("this"));
      const enabled = !(this.disabled === true || this.getAttribute('aria-disabled') === 'true');
      const focused = document.activeElement === this || this.contains(document.activeElement);
      let checked = null;
      if (this.tagName === 'INPUT' && (this.type === 'checkbox' || this.type === 'radio')) {
        checked = !!this.checked;
      } else if (this.hasAttribute('aria-checked')) {
        checked = this.getAttribute('aria-checked') === 'true';
      }
      return { value, enabled, focused, checked };
    }
    """

    static func prepareTypingFunction(append: Bool) -> String {
        if append {
            return """
            function() {
              this.focus();
              if ('value' in this && typeof this.setSelectionRange === 'function') {
                const len = String(this.value || '').length;
                try { this.setSelectionRange(len, len); } catch (e) {}
              } else {
                const r = document.createRange();
                r.selectNodeContents(this);
                r.collapse(false);
                const s = window.getSelection();
                s.removeAllRanges();
                s.addRange(r);
              }
              return document.activeElement === this || this.contains(document.activeElement);
            }
            """
        }
        return """
        function() {
          this.focus();
          if ('value' in this && typeof this.select === 'function') {
            try { this.select(); } catch (e) {}
          } else {
            const r = document.createRange();
            r.selectNodeContents(this);
            const s = window.getSelection();
            s.removeAllRanges();
            s.addRange(r);
          }
          return document.activeElement === this || this.contains(document.activeElement);
        }
        """
    }
}
