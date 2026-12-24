import AppKit
import SwiftUI

@MainActor
final class QuietBarAppDelegate: NSObject, NSApplicationDelegate {
    let engine = MenuBarHiderEngine()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        engine.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        engine.stop()
    }
}

@main
struct QuietBarApp: App {
    @NSApplicationDelegateAdaptor(QuietBarAppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            QuietBarPopoverView(engine: appDelegate.engine)
        } label: {
            MenuBarLabelView(engine: appDelegate.engine)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var engine: MenuBarHiderEngine

    var body: some View {
        let anyHidden = engine.hideProtectionOverride || engine.hideNowPlaying
        Image(systemName: anyHidden ? "eye.slash" : "eye")
            .accessibilityLabel("QuietBar")
    }
}

private enum StatusBadge: Equatable {
    case needsPermission
    case hidden
    case active

    var label: String {
        switch self {
        case .needsPermission:
            return L10n.tr("badge.needsPermission")
        case .hidden:
            return L10n.tr("badge.hidden")
        case .active:
            return L10n.tr("badge.active")
        }
    }

    var tintColor: Color {
        switch self {
        case .needsPermission:
            return .orange
        case .hidden, .active:
            return .green
        }
    }
}

struct QuietBarPopoverView: View {
    @ObservedObject var engine: MenuBarHiderEngine

    private var needsAnyPermission: Bool {
        (engine.hideProtectionOverride && (!engine.hasUniversalAccessWrite || !engine.hasControlCenterAccess))
            || (engine.hideNowPlaying && !engine.hasLiveActivitiesWrite)
    }

    private var activeSummaryText: String {
        let count = engine.detectedOverrideClients.count
        if count == 0 {
            return L10n.tr("clients.none")
        }
        let names = engine.detectedOverrideClients.prefix(4).map(\.displayName).joined(separator: ", ")
        let suffix = count > 4 ? " +\(count - 4)" : ""
        if count == 1 {
            return L10n.tr("clients.summary.one", names)
        }
        return L10n.tr("clients.summary.many", count, names + suffix)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: "menubar.rectangle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.secondary)
                Text("QuietBar")
                    .font(.headline)
                Spacer()
                Button {
                    engine.reapplyAll()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 12, weight: .medium))
                }
                .buttonStyle(.borderless)
                .help(L10n.tr("action.reapply.help"))
            }

            Divider()

            // Main 2 Toggles
            VStack(spacing: 10) {
                FeatureToggleRow(
                    icon: "square.3.layers.3d.top.filled",
                    iconColor: .blue,
                    title: L10n.tr("feature.protectionOverride.title"),
                    subtitle: activeSummaryText,
                    badge: protectionOverrideBadge,
                    isOn: $engine.hideProtectionOverride
                )

                FeatureToggleRow(
                    icon: "waveform",
                    iconColor: .secondary,
                    title: L10n.tr("feature.nowPlaying.title"),
                    subtitle: L10n.tr("feature.nowPlaying.subtitle"),
                    badge: nowPlayingBadge,
                    isOn: $engine.hideNowPlaying
                )
            }

            // Permissions (1-click Full Disk Access + optional scoped 2-file fallback)
            if needsAnyPermission {
                Divider()

                VStack(alignment: .leading, spacing: 8) {
                    Label(L10n.tr("permissions.header"), systemImage: "lock.open")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    VStack(alignment: .leading, spacing: 7) {
                        Text(L10n.tr("permissions.fullDiskAccess.detail"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        Button {
                            runPermissionFlow { engine.openFullDiskAccessSettings() }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "gearshape")
                                    .font(.system(size: 11, weight: .semibold))
                                Text(L10n.tr("permissions.fullDiskAccess.button"))
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(9)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.05))
                    )

                    DisclosureGroup(isExpanded: $engine.showScopedPermissions) {
                        VStack(alignment: .leading, spacing: 6) {
                            if engine.hideProtectionOverride && !engine.hasUniversalAccessWrite {
                                PermissionRow(
                                    title: L10n.tr("permissions.universalAccess.title"),
                                    detail: "com.apple.universalaccess.plist",
                                    action: { runPermissionFlow { engine.grantUniversalAccess() } }
                                )
                            }

                            if engine.hideProtectionOverride && !engine.hasControlCenterAccess {
                                PermissionRow(
                                    title: L10n.tr("permissions.controlCenter.title"),
                                    detail: "group.com.apple.controlcenter/Preferences",
                                    action: { runPermissionFlow { engine.grantControlCenterAccess() } }
                                )
                            }

                            if engine.hideNowPlaying && !engine.hasLiveActivitiesWrite {
                                PermissionRow(
                                    title: L10n.tr("permissions.liveActivities.title"),
                                    detail: "com.apple.liveactivitiesd.plist",
                                    action: { runPermissionFlow { engine.grantLiveActivitiesAccess() } }
                                )
                            }
                        }
                        .padding(.top, 6)
                    } label: {
                        Text(L10n.tr("permissions.scopedToggle"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if let note = engine.statusNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Divider()

            // Footer controls
            HStack {
                Toggle(L10n.tr("footer.launchAtLogin"), isOn: Binding(
                    get: { engine.launchAtLogin },
                    set: { engine.setLaunchAtLogin($0) }
                ))
                .toggleStyle(.checkbox)
                .font(.caption)

                Spacer()

                Button(L10n.tr("footer.restore")) {
                    engine.restoreMacOSDefaults()
                }
                .buttonStyle(.borderless)
                .font(.caption)
                .foregroundStyle(.secondary)
                .help(L10n.tr("footer.restore.help"))

                Button(L10n.tr("footer.quit")) {
                    NSApp.terminate(nil)
                }
                .buttonStyle(.borderless)
                .font(.caption)
            }
        }
        .padding(14)
        .frame(width: 320)
        .onAppear {
            engine.refreshState()
        }
    }

    private func runPermissionFlow(_ action: @escaping @MainActor () -> Void) {
        NSApp.keyWindow?.orderOut(nil)
        DispatchQueue.main.async {
            action()
        }
    }

    private var protectionOverrideBadge: StatusBadge? {
        guard engine.hideProtectionOverride else { return nil }
        if !engine.hasUniversalAccessWrite || !engine.hasControlCenterAccess {
            return .needsPermission
        }
        let allHidden = engine.detectedOverrideClients.allSatisfy(\.isHidden)
        return (allHidden && engine.fallbackIconHiddenInSystem) ? .hidden : .active
    }

    private var nowPlayingBadge: StatusBadge? {
        guard engine.hideNowPlaying else { return nil }
        if !engine.hasLiveActivitiesWrite {
            return .needsPermission
        }
        return engine.nowPlayingHiddenInSystem ? .hidden : .active
    }
}

private struct FeatureToggleRow: View {
    let icon: String
    let iconColor: Color
    let title: String
    let subtitle: String
    let badge: StatusBadge?
    @Binding var isOn: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(iconColor.opacity(0.14))
                    .frame(width: 28, height: 28)
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(iconColor)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .medium))
                    if let badge {
                        Text(badge.label)
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(
                                Capsule().fill(badge.tintColor.opacity(badge == .needsPermission ? 0.18 : 0.16))
                            )
                            .foregroundStyle(badge.tintColor)
                    }
                }
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 4)

            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
        }
    }
}

private struct PermissionRow: View {
    let title: String
    let detail: String
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.medium))
                Text(detail)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            Button(L10n.tr("permissions.allowButton"), action: action)
                .controlSize(.small)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
    }
}
