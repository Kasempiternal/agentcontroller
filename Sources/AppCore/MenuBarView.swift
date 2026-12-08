import SwiftUI

/// Menu-bar popover showing live status, Focus Guard toggle, client readiness, and recent tool calls.
public struct MenuBarView: View {
    @Environment(AppState.self) private var state
    @Environment(\.openWindow) private var openWindow

    public init() {}

    public var body: some View {
        @Bindable var state = state
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                AppMark(size: 30)
                VStack(alignment: .leading, spacing: 1) {
                    Text("AgentController")
                        .font(.system(size: 13.5, weight: .bold))
                    Text("v" + AppMeta.appVersion)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(Theme.mint)
                }
                Spacer()
                ServerStatusBadge(isRunning: state.isServerRunning, port: state.serverPort, compact: true)
            }

            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack(spacing: 8) {
                    StatTile(value: "\(state.requestCount)", label: "Calls", systemImage: "bolt.fill")
                    StatTile(
                        value: Formatters.uptime(since: state.serverStartedAt, now: context.date),
                        label: "Uptime",
                        systemImage: "clock.fill"
                    )
                }
            }

            if !(state.accessibilityGranted && state.screenRecordingGranted) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(Theme.attention)
                    Text("Permissions needed. Open dashboard to grant.")
                        .font(.caption)
                        .foregroundStyle(Theme.attention)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.attention.opacity(0.12)))
            }

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Focus Guard")
                            .font(.callout.weight(.semibold))
                        StatusChip(
                            text: state.focusGuardEnabled ? "Protected" : "Off",
                            color: state.focusGuardEnabled ? Theme.ok : Theme.attention,
                            dot: true
                        )
                    }
                    Text(state.focusGuardEnabled ? "Blocking focus and cursor steals" : "Foreground calls allowed")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 6)
                Toggle("Focus Guard", isOn: $state.focusGuardEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Theme.accent)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.border.opacity(0.8), lineWidth: 0.75))

            HStack(spacing: 8) {
                MiniClientBadge(name: "Antigravity", connected: state.antigravityStatus.isConnected)
                MiniClientBadge(name: "Claude Code", connected: state.claudeCodeStatus.isConnected)
            }

            if !state.recentCalls.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("RECENT")
                        .font(.system(size: 10, weight: .semibold))
                        .tracking(0.8)
                        .foregroundStyle(.secondary)
                    RecentCallsList(calls: state.recentCalls, limit: 4, compact: true)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Theme.surface))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Theme.border.opacity(0.8), lineWidth: 0.75))
            }

            Rectangle()
                .fill(Theme.border.opacity(0.75))
                .frame(height: 0.75)

            HStack {
                Button {
                    NSApplication.shared.activate(ignoringOtherApps: true)
                    openWindow(id: "main")
                } label: {
                    Label("Open Dashboard", systemImage: "macwindow")
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accentStrong)
                Spacer()
                Button("Quit") { NSApplication.shared.terminate(nil) }
                    .buttonStyle(.bordered)
            }
            .controlSize(.small)
        }
        .padding(14)
        .frame(width: 324)
        .background(Theme.canvas)
        .onAppear { state.updatePermissions() }
    }
}

private struct MiniClientBadge: View {
    let name: String
    let connected: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(connected ? Theme.ok : Theme.attention)
                .frame(width: 6, height: 6)
            Text(name)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Spacer(minLength: 2)
            Text(connected ? "Ready" : "Setup")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(connected ? Theme.ok : Theme.attention)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Theme.surface))
        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Theme.border.opacity(0.75), lineWidth: 0.5))
    }
}
