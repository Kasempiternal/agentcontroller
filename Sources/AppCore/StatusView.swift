import AccessibilityEngine
import SwiftUI

public struct StatusView: View {
    @Environment(AppState.self) private var state

    public init() {}

    public var body: some View {
        @Bindable var state = state
        VStack(spacing: 0) {
            header
            ScrollView {
                VStack(spacing: 10) {
                    statsStrip
                    focusGuardCard(isOn: $state.focusGuardEnabled)
                    permissionsCard
                    clientsCard
                    activityCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer
        }
        .frame(width: 552, height: 696)
        .background(Theme.canvas)
        .onAppear { state.updatePermissions() }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            AppMark(size: 40)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text("AgentController")
                        .font(.system(size: 18, weight: .bold))
                    Text("v" + AppMeta.appVersion)
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(Theme.mint)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Theme.accent.opacity(0.16)))
                        .overlay(Capsule().strokeBorder(Theme.accent.opacity(0.35), lineWidth: 0.5))
                }
                Text("Background-first native automation over MCP")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            ServerStatusBadge(isRunning: state.isServerRunning, port: state.serverPort)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .background(
            LinearGradient(
                colors: [Theme.accent.opacity(0.18), Theme.teal.opacity(0.05), Theme.canvas],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .overlay(alignment: .bottom) {
            Rectangle().fill(Theme.border.opacity(0.75)).frame(height: 0.75)
        }
    }

    // MARK: - Metrics Strip

    private var statsStrip: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            HStack(spacing: 8) {
                StatTile(value: "\(state.requestCount)", label: "Calls", systemImage: "bolt.fill")
                StatTile(
                    value: Formatters.uptime(since: state.serverStartedAt, now: context.date),
                    label: "Uptime",
                    systemImage: "clock.fill"
                )
                StatTile(
                    value: "\(state.desktopToolCount) / \(state.iosToolCount)",
                    label: "Mac / iOS",
                    systemImage: "wrench.and.screwdriver.fill"
                )
                StatTile(
                    value: state.defaultBrowserName,
                    label: "Browser",
                    systemImage: "safari.fill"
                )
            }
        }
    }

    // MARK: - Focus Guard

    private func focusGuardCard(isOn: Binding<Bool>) -> some View {
        let protected = isOn.wrappedValue
        return StudioCard {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: protected ? "shield.lefthalf.filled.badge.checkmark" : "shield.slash")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(protected ? Theme.ok : Theme.attention)
                    .frame(width: 34, height: 34)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill((protected ? Theme.ok : Theme.attention).opacity(0.14))
                    )
                    .contentTransition(.symbolEffect(.replace))
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Text("Focus Guard")
                            .font(.system(size: 13.5, weight: .semibold))
                        StatusChip(
                            text: protected ? "Protected" : "Off",
                            color: protected ? Theme.ok : Theme.attention,
                            dot: true
                        )
                    }
                    Text(
                        protected
                            ? "Background-only mode active. Focus-stealing calls and cursor warps are refused."
                            : "Foreground calls are currently allowed. Turn on to block focus stealing."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                Toggle("Focus Guard", isOn: isOn)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .tint(Theme.accent)
            }
        }
    }

    // MARK: - Permissions

    private var permissionsCard: some View {
        let bothGranted = state.accessibilityGranted && state.screenRecordingGranted
        return StudioCard(
            title: "Permissions",
            systemImage: "lock.shield",
            headerTrailing: {
                Button {
                    state.updatePermissions()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .help("Re-check macOS TCC permissions and client status")
            },
            content: {
                if bothGranted {
                    HStack(spacing: 8) {
                        CompactPermissionPill(
                            title: "Accessibility",
                            systemImage: "hand.point.up.left.fill"
                        )
                        CompactPermissionPill(
                            title: "Screen Recording",
                            systemImage: "rectangle.dashed.badge.record"
                        )
                    }
                } else {
                    VStack(spacing: 8) {
                        PermissionLine(
                            title: "Accessibility",
                            detail: "Inspect and operate app controls",
                            systemImage: "hand.point.up.left.fill",
                            granted: state.accessibilityGranted
                        ) {
                            PermissionChecker.requestAccessibility()
                            if let url = AppMeta.privacyAccessibilityURL { NSWorkspace.shared.open(url) }
                        }
                        Divider()
                        PermissionLine(
                            title: "Screen Recording",
                            detail: "Capture windows cleanly in the background",
                            systemImage: "rectangle.dashed.badge.record",
                            granted: state.screenRecordingGranted
                        ) {
                            PermissionChecker.requestScreenRecording()
                            if let url = AppMeta.privacyScreenCaptureURL { NSWorkspace.shared.open(url) }
                        }
                    }
                }
            }
        )
    }

    // MARK: - Client Integrations (Antigravity + Claude Code)

    private var clientsCard: some View {
        StudioCard(
            title: "Client Integrations",
            systemImage: "point.3.connected.trianglepath.dotted",
            headerTrailing: {
                HStack(spacing: 6) {
                    CopyButton(text: mcpJSONSnippet, label: "Copy MCP JSON")
                    CopyButton(text: bridgeCommandDisplay, label: "Copy CLI")
                }
                .controlSize(.mini)
                .buttonStyle(.bordered)
            },
            content: {
                VStack(spacing: 8) {
                    ClientIntegrationRow(
                        client: .antigravity,
                        detail: "~/.gemini/config/mcp_config.json",
                        status: state.antigravityStatus,
                        isInstalling: state.installingClient == .antigravity,
                        disabled: state.installingClient != nil
                    ) {
                        state.installClient(.antigravity)
                    }

                    Rectangle()
                        .fill(Theme.border.opacity(0.6))
                        .frame(height: 0.75)

                    ClientIntegrationRow(
                        client: .claudeCode,
                        detail: "~/.claude.json + hook + skill",
                        status: state.claudeCodeStatus,
                        isInstalling: state.installingClient == .claudeCode,
                        disabled: state.installingClient != nil
                    ) {
                        state.installClient(.claudeCode)
                    }

                    if let feedback = state.installFeedback {
                        HStack(spacing: 6) {
                            Image(systemName: feedback.succeeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(feedback.succeeded ? Theme.ok : Theme.attention)
                            Text(feedback.summary)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            Button {
                                state.installFeedback = nil
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill((feedback.succeeded ? Theme.ok : Theme.attention).opacity(0.12))
                        )
                    }
                }
            }
        )
    }

    // MARK: - Activity

    private var activityCard: some View {
        StudioCard(
            title: "Recent Activity",
            systemImage: "waveform.path.ecg",
            headerTrailing: {
                if !state.recentCalls.isEmpty {
                    Button("Clear") {
                        state.clearRecentCalls()
                    }
                    .font(.caption2.weight(.medium))
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            },
            content: {
                if state.recentCalls.isEmpty {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Theme.accent.opacity(0.45))
                            .frame(width: 6, height: 6)
                        Text("Ready for agent tool calls on 127.0.0.1")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                } else {
                    RecentCallsList(calls: state.recentCalls, limit: 6, compact: false)
                }
            }
        )
    }

    // MARK: - Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Circle()
                .fill(state.accessibilityGranted && state.screenRecordingGranted ? Theme.ok : Theme.attention)
                .frame(width: 6, height: 6)
            Text(
                state.accessibilityGranted && state.screenRecordingGranted
                    ? "Ready. Agents can drive macOS, WebKit, Safari, and iOS in the background."
                    : "Grant the permissions above to enable background automation."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            Spacer(minLength: 8)
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .controlSize(.small)
                .buttonStyle(.bordered)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Theme.surface.opacity(0.75))
        .overlay(alignment: .top) {
            Rectangle().fill(Theme.border.opacity(0.75)).frame(height: 0.75)
        }
    }

    // MARK: - Data

    private var bridgeCommandDisplay: String {
        let launch = SetupManager.mcpLaunch
        let command = (launch.command as NSString).abbreviatingWithTildeInPath
        return ([command] + launch.args).joined(separator: " ")
    }

    private var mcpJSONSnippet: String {
        let launch = SetupManager.mcpLaunch
        let iosPath = SetupManager.shared.iosServerDir.appendingPathComponent("dist/cli.js").path
        let args = launch.args.map { "\"\($0)\"" }.joined(separator: ", ")
        return """
        {
          "mcpServers": {
            "agentcontroller": {
              "command": "\(launch.command)",
              "args": [\(args)],
              "disabled": false
            },
            "agentcontroller-ios": {
              "command": "node",
              "args": ["\(iosPath)"],
              "disabled": false
            }
          }
        }
        """
    }
}

private struct CompactPermissionPill: View {
    let title: String
    let systemImage: String

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.ok)
                .frame(width: 24, height: 24)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(Theme.ok.opacity(0.14)))
            Text(title)
                .font(.system(size: 12.5, weight: .medium))
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            StatusChip(text: "Granted", color: Theme.ok)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 7)
        .frame(maxWidth: .infinity)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Theme.surfaceWell))
        .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Theme.border.opacity(0.65), lineWidth: 0.5))
        .accessibilityElement(children: .combine)
    }
}

private struct ClientIntegrationRow: View {
    let client: SetupManager.ClientIntegration
    let detail: String
    let status: SetupManager.ClientStatus
    let isInstalling: Bool
    let disabled: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: client == .antigravity ? "sparkles.rectangle.stack" : "terminal.fill")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(status.isConnected ? Theme.mint : Theme.teal)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill((status.isConnected ? Theme.ok : Theme.teal).opacity(0.14))
                )
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(client.displayName)
                        .font(.callout.weight(.semibold))
                    if status.isConnected && status.iosRegistered {
                        StatusChip(text: "Mac + iOS", color: Theme.ok, dot: true)
                    } else if status.isConnected {
                        StatusChip(text: "Mac Ready", color: Theme.ok, dot: true)
                    } else if status.desktopRegistered {
                        StatusChip(text: "MCP Only", color: Theme.attention, dot: true)
                    } else {
                        StatusChip(text: "Not Set Up", color: Theme.attention)
                    }
                }
                Text(detail)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if isInstalling {
                ProgressView()
                    .controlSize(.small)
            } else if status.isConnected {
                Button("Sync", action: action)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(disabled)
            } else {
                Button("Install", action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accentStrong)
                    .controlSize(.small)
                    .disabled(disabled)
            }
        }
    }
}

private struct PermissionLine: View {
    let title: String
    let detail: String
    let systemImage: String
    let granted: Bool
    let action: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.body)
                .foregroundStyle(granted ? Theme.ok : Theme.attention)
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill((granted ? Theme.ok : Theme.attention).opacity(0.14))
                )
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.callout.weight(.semibold))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if granted {
                StatusChip(text: "Granted", color: Theme.ok)
            } else {
                Button("Enable", action: action)
                    .buttonStyle(.borderedProminent)
                    .tint(Theme.accentStrong)
                    .controlSize(.small)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
