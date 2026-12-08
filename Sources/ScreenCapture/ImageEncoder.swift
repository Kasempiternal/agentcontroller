import AppKit
import Foundation

public struct ImageEncoder {
    public static func pngData(from image: CGImage) -> Data {
        let rep = NSBitmapImageRep(cgImage: image)
        return rep.representation(using: .png, properties: [:]) ?? Data()
    }

    /// JPEG encode at `quality` (0...1). Much smaller than PNG for screenshots, which
    /// keeps base64 payloads from flooding an LLM's context window.
    public static func jpegData(from image: CGImage, quality: CGFloat) -> Data {
        let rep = NSBitmapImageRep(cgImage: image)
        let q = max(0, min(1, quality))
        return rep.representation(using: .jpeg, properties: [.compressionFactor: q]) ?? Data()
    }

    /// Downscale so the longest side is at most `longestSide` px, preserving aspect ratio.
    /// Returns the original image untouched when it already fits (no needless redraw).
    public static func downscaled(_ image: CGImage, longestSide: Int) -> CGImage {
        guard longestSide > 0 else { return image }
        let w = image.width
        let h = image.height
        let longest = max(w, h)
        guard longest > longestSide else { return image }

        let scale = CGFloat(longestSide) / CGFloat(longest)
        let newW = max(1, Int((CGFloat(w) * scale).rounded()))
        let newH = max(1, Int((CGFloat(h) * scale).rounded()))

        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        let preferredSpace = image.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let context = CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: preferredSpace,
            bitmapInfo: bitmapInfo
        ) ?? CGContext(
            data: nil,
            width: newW,
            height: newH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: bitmapInfo
        )
        guard let ctx = context else { return image }

        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: newW, height: newH))
        return ctx.makeImage() ?? image
    }

    /// Encode a captured image with the agent-friendly defaults applied: optional
    /// downscale to a max longest side, then JPEG (smaller) or PNG. Returns the encoded
    /// bytes plus the matching MIME type for `ToolResult.image`. Captures arrive already
    /// at their final size, so the downscale is a no-op unless the caller bypassed that.
    public static func encode(
        _ image: CGImage,
        maxLongestSide: Int?,
        format: ImageFormat,
        quality: CGFloat
    ) throws -> (data: Data, mimeType: String) {
        var img = image
        if let cap = maxLongestSide {
            img = downscaled(img, longestSide: cap)
        }
        let encoded: (data: Data, mimeType: String)
        switch format {
        case .png:
            encoded = (pngData(from: img), "image/png")
        case .jpeg:
            encoded = (jpegData(from: img, quality: quality), "image/jpeg")
        }
        // The encoders return empty Data on failure; an empty "image" would reach the
        // agent as a successful screenshot with nothing in it.
        guard !encoded.data.isEmpty else { throw CaptureError.encodingFailed }
        return encoded
    }
}

public enum ImageFormat: Sendable, Equatable {
    case png
    case jpeg

    /// Parse a tool-supplied format string, returning `nil` on unrecognized non-empty values.
    /// Absent or empty values default to JPEG.
    public static func parse(_ raw: String?) -> ImageFormat? {
        guard let raw, !raw.isEmpty else { return .jpeg }
        switch raw.lowercased() {
        case "png": return .png
        case "jpeg", "jpg": return .jpeg
        default: return nil
        }
    }
}
