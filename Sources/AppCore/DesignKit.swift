import AppKit
import SwiftUI

/// Shared metadata, settings URLs, and reusable components for both StatusView and MenuBarView.
public enum AppMeta {
    public static var appVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "4.0.0"
    }

    public static let privacyAccessibilityURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    public static let privacyScreenCaptureURL = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
}

/// Emerald-obsidian dark studio and crisp slate-emerald light adaptive palette.
enum Theme {
    private static func adaptive(dark: (CGFloat, CGFloat, CGFloat), light: (CGFloat, CGFloat, CGFloat)) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            let c = isDark ? dark : light
            return NSColor(srgbRed: c.0, green: c.1, blue: c.2, alpha: 1.0)
        })
    }

    static let canvas = adaptive(dark: (0.043, 0.067, 0.075), light: (0.957, 0.973, 0.969))
    static let surface = adaptive(dark: (0.067, 0.102, 0.114), light: (1.000, 1.000, 1.000))
    static let surfaceWell = adaptive(dark: (0.049, 0.078, 0.088), light: (0.925, 0.953, 0.945))
    static let border = adaptive(dark: (0.145, 0.220, 0.243), light: (0.820, 0.882, 0.863))

    static let accent = adaptive(dark: (0.063, 0.725, 0.506), light: (0.020, 0.588, 0.412))
    static let mint = adaptive(dark: (0.204, 0.827, 0.600), light: (0.051, 0.580, 0.533))
    static let teal = adaptive(dark: (0.078, 0.722, 0.651), light: (0.059, 0.463, 0.431))
    /// Deeper emerald clearing 4.5:1 contrast with white text in both appearances.
    static let accentStrong = Color(.sRGB, red: 0.016, green: 0.471, blue: 0.341, opacity: 1.0)

    static let ok = adaptive(dark: (0.133, 0.773, 0.549), light: (0.020, 0.588, 0.412))
    static let attention = adaptive(dark: (0.961, 0.620, 0.043), light: (0.851, 0.467, 0.024))
    static let down = adaptive(dark: (0.973, 0.443, 0.443), light: (0.863, 0.149, 0.149))

    static let cardRadius: CGFloat = 12
    static let cardPadding: CGFloat = 12
}

/// Vector emerald-obsidian studio mark rendered in the dashboard header and menu-bar popover.
struct AppMark: View {
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            Color(.sRGB, red: 0.055, green: 0.220, blue: 0.180, opacity: 1.0),
                            Color(.sRGB, red: 0.031, green: 0.114, blue: 0.118, opacity: 1.0),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
            RoundedRectangle(cornerRadius: size * 0.26, style: .continuous)
                .strokeBorder(Theme.mint.opacity(0.45), lineWidth: 1)
            Image(systemName: "rectangle.3.group.bubble.left.fill")
                .font(.system(size: size * 0.46, weight: .semibold))
                .foregroundStyle(
                    LinearGradient(
                        colors: [Theme.mint, Theme.teal],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
        }
        .frame(width: size, height: size)
        .shadow(color: Theme.accent.opacity(0.28), radius: 8, y: 2)
        .accessibilityHidden(true)
    }
}

struct StudioCard<HeaderTrailing: View, Content: View>: View {
    var title: String?
    var systemImage: String?
    @ViewBuilder var headerTrailing: HeaderTrailing
    @ViewBuilder var content: Content

    init(
        title: String? = nil,
        systemImage: String? = nil,
        @ViewBuilder headerTrailing: () -> HeaderTrailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.systemImage = systemImage
        self.headerTrailing = headerTrailing()
        self.content = content()
    }

    init(
        title: String? = nil,
        systemImage: String? = nil,
        @ViewBuilder content: () -> Content
    ) where HeaderTrailing == EmptyView {
        self.title = title
        self.systemImage = systemImage
        self.headerTrailing = EmptyView()
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            if let title {
                HStack(spacing: 6) {
                    Label {
                        Text(title.uppercased())
                            .font(.system(size: 10.5, weight: .semibold))
                            .tracking(0.8)
                    } icon: {
                        if let systemImage {
                            Image(systemName: systemImage)
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(Theme.teal)
                        }
                    }
                    .labelStyle(.titleAndIcon)
                    .foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    headerTrailing
                }
            }
            content
        }
        .padding(Theme.cardPadding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .fill(Theme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Theme.cardRadius, style: .continuous)
                .strokeBorder(Theme.border.opacity(0.85), lineWidth: 0.75)
        )
    }
}

struct LiveDot: View {
    var color: Color
    var pulsing: Bool
    var size: CGFloat = 8

    var body: some View {
        ZStack {
            if pulsing {
                PulseRing(color: NSColor(color).withAlphaComponent(0.38), diameter: size * 2.3)
                    .frame(width: size * 2.3, height: size * 2.3)
            }
            Circle()
                .fill(color)
                .frame(width: size, height: size)
                .shadow(color: color.opacity(0.55), radius: pulsing ? 3 : 0)
        }
        .frame(width: size * 2.3, height: size * 2.3)
        .accessibilityHidden(true)
    }
}

/// Core Animation layer pulse so the idle menu-bar app spends zero main-thread CPU per frame.
struct PulseRing: NSViewRepresentable {
    var color: NSColor
    var diameter: CGFloat

    func makeNSView(context: Context) -> PulseRingView {
        let view = PulseRingView()
        view.configure(color: color, diameter: diameter)
        return view
    }

    func updateNSView(_ view: PulseRingView, context: Context) {
        view.configure(color: color, diameter: diameter)
    }
}

final class PulseRingView: NSView {
    private let ring = CAShapeLayer()
    private var configuredColor: NSColor?
    private var configuredDiameter: CGFloat?
    static let animationKey = "agentcontroller.pulse"

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.addSublayer(ring)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(color: NSColor, diameter: CGFloat) {
        configuredColor = color
        applyFillColor()
        guard configuredDiameter != diameter else { return }
        configuredDiameter = diameter
        ring.path = CGPath(ellipseIn: CGRect(x: 0, y: 0, width: diameter, height: diameter), transform: nil)
        ring.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
        needsLayout = true
        if ring.animation(forKey: Self.animationKey) == nil { restartAnimation() }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        applyFillColor()
    }

    private func applyFillColor() {
        guard let color = configuredColor else { return }
        effectiveAppearance.performAsCurrentDrawingAppearance {
            ring.fillColor = color.cgColor
        }
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        ring.position = CGPoint(x: bounds.midX, y: bounds.midY)
        CATransaction.commit()
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        restartAnimation()
    }

    private func restartAnimation() {
        ring.removeAnimation(forKey: Self.animationKey)
        guard window != nil else { return }
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            ring.opacity = 0.5
            return
        }
        ring.opacity = 0
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.4
        scale.toValue = 1.0
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1.0
        fade.toValue = 0.0
        let group = CAAnimationGroup()
        group.animations = [scale, fade]
        group.duration = 1.6
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        group.repeatCount = .infinity
        group.isRemovedOnCompletion = false
        ring.add(group, forKey: Self.animationKey)
    }
}

struct ServerStatusBadge: View {
    let isRunning: Bool
    let port: UInt16?
    var compact: Bool = false
    @State private var copied = false
    @State private var hovered = false

    private var endpointText: String? {
        guard isRunning, let port, port > 0 else { return nil }
        return "127.0.0.1:\(port)"
    }

    var body: some View {
        if compact {
            HStack(spacing: 4) {
                LiveDot(color: isRunning ? Theme.ok : Theme.down, pulsing: isRunning, size: 7)
                Text(isRunning ? (port.map { $0 > 0 ? ":\($0)" : "Live" } ?? "Live") : "Stopped")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(isRunning ? Theme.mint : Theme.down)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Capsule().fill((isRunning ? Theme.ok : Theme.down).opacity(0.14)))
        } else {
            Button {
                guard let endpointText else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(endpointText, forType: .string)
                withAnimation(.snappy) { copied = true }
                Task {
                    try? await Task.sleep(for: .seconds(1.4))
                    withAnimation(.snappy) { copied = false }
                }
            } label: {
                HStack(spacing: 7) {
                    LiveDot(color: isRunning ? Theme.ok : Theme.down, pulsing: isRunning, size: 7)
                    VStack(alignment: .leading, spacing: 0) {
                        Text(copied ? "Copied" : (isRunning ? "Live" : "Stopped"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(copied ? Theme.mint : .primary)
                        if let endpointText {
                            Text(verbatim: endpointText)
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if endpointText != nil {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(copied ? Theme.mint : .secondary)
                    }
                }
                .padding(.leading, 6)
                .padding(.trailing, 11)
                .padding(.vertical, 6)
                .background(
                    Capsule().fill(Theme.surface.opacity(hovered ? 0.98 : 0.86))
                )
                .overlay(
                    Capsule().strokeBorder(
                        (copied ? Theme.mint : (hovered ? Theme.accent : Theme.border)).opacity(0.9),
                        lineWidth: 0.75
                    )
                )
            }
            .buttonStyle(.plain)
            .disabled(endpointText == nil)
            .onHover { hovered = $0 }
            .help(endpointText.map { "Click to copy \($0)" } ?? "Server stopped")
            .accessibilityElement(children: .combine)
            .accessibilityLabel(endpointText.map { "MCP server live on \($0), click to copy" } ?? "MCP server stopped")
        }
    }
}

struct RecentCallsList: View {
    let calls: [AppState.ToolCall]
    let limit: Int
    let compact: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 5)) { context in
            VStack(spacing: compact ? 4 : 6) {
                ForEach(calls.prefix(limit)) { call in
                    HStack(spacing: 8) {
                        Circle()
                            .fill(call.succeeded ? Theme.ok : Theme.down)
                            .frame(width: compact ? 5 : 6, height: compact ? 5 : 6)
                        Text(call.name)
                            .font(.system(size: compact ? 11.5 : 12.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Spacer(minLength: 6)
                        if let ms = call.durationMs {
                            Text(Formatters.duration(ms))
                                .font(.system(size: compact ? 10 : 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(call.succeeded ? Theme.teal : Theme.down)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(
                                    Capsule().fill((call.succeeded ? Theme.teal : Theme.down).opacity(0.12))
                                )
                        }
                        Text(Formatters.ago(call.at, now: context.date))
                            .font(.system(size: compact ? 10.5 : 11, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(minWidth: compact ? 42 : 48, alignment: .trailing)
                    }
                    .padding(.vertical, compact ? 1 : 2)
                }
            }
        }
    }
}

struct StatTile: View {
    let value: String
    let label: String
    var systemImage: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.teal)
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Text(value)
                .font(.system(size: 16, weight: .semibold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.65)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Theme.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Theme.border.opacity(0.85), lineWidth: 0.75)
        )
        .accessibilityElement(children: .combine)
    }
}

struct StatusChip: View {
    let text: String
    let color: Color
    var dot: Bool = false

    var body: some View {
        HStack(spacing: 5) {
            if dot {
                Circle()
                    .fill(color)
                    .frame(width: 5.5, height: 5.5)
            }
            Text(text)
                .font(.system(size: 11, weight: .semibold))
                .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .foregroundStyle(color)
        .background(Capsule().fill(color.opacity(0.15)))
        .overlay(Capsule().strokeBorder(color.opacity(0.32), lineWidth: 0.5))
        .fixedSize(horizontal: true, vertical: false)
    }
}

struct CopyButton: View {
    let text: String
    var label: String = "Copy"
    @State private var copied = false

    var body: some View {
        Button {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            withAnimation(.snappy) { copied = true }
            Task {
                try? await Task.sleep(for: .seconds(1.4))
                withAnimation(.snappy) { copied = false }
            }
        } label: {
            Label(copied ? "Copied" : label, systemImage: copied ? "checkmark" : "doc.on.doc")
                .contentTransition(.symbolEffect(.replace))
        }
        .help("Copy to clipboard")
    }
}

public enum Formatters {
    public static func uptime(since start: Date?, now: Date) -> String {
        guard let start else { return "-" }
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        switch seconds {
        case ..<60: return "\(seconds)s"
        case ..<3600: return "\(seconds / 60)m"
        case ..<86_400: return String(format: "%dh %02dm", seconds / 3600, (seconds % 3600) / 60)
        default: return "\(seconds / 86_400)d \((seconds % 86_400) / 3600)h"
        }
    }

    public static func ago(_ date: Date, now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(date)))
        switch seconds {
        case ..<5: return "now"
        case ..<60: return "\(seconds)s ago"
        case ..<3600: return "\(seconds / 60)m ago"
        default: return "\(seconds / 3600)h ago"
        }
    }

    public static func duration(_ milliseconds: Int) -> String {
        let clamped = max(0, milliseconds)
        if clamped < 1_000 { return "\(clamped)ms" }
        let seconds = Double(clamped) / 1_000.0
        if seconds < 10.0 { return String(format: "%.1fs", seconds) }
        return "\(Int(seconds.rounded()))s"
    }
}
