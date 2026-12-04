import SwiftUI
import TeleporterCore

struct SidebarView: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            deviceStatusCard
                .padding(10)

            Divider()

            List(SidebarSection.allCases, selection: $state.selectedSection) { section in
                HStack {
                    Label(section.rawValue, systemImage: section.systemImage)
                    Spacer()
                    if let badge = badgeCount(for: section), badge > 0 {
                        Text("\(badge)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.18), in: Capsule())
                    }
                }
                .tag(section)
            }
            .listStyle(.sidebar)
        }
        .navigationTitle("Teleporter Studio")
    }

    @ViewBuilder
    private var deviceStatusCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            if state.resolvedADBPath == nil {
                Label("ADB Not Found", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.orange)
                Text("brew install --cask android-platform-tools")
                    .font(.caption2.monospaced())
                    .textSelection(.enabled)
                    .foregroundStyle(.secondary)
                Button("Re-check ADB") {
                    state.refreshADBPath()
                    state.startMonitoringDevices()
                }
                .controlSize(.small)
            } else if let device = state.selectedDevice {
                HStack(spacing: 6) {
                    Circle()
                        .fill(device.state.isReady ? Color.green : Color.orange)
                        .frame(width: 8, height: 8)
                    Text(device.displayName)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }

                if device.state == .unauthorized {
                    Text("Unlock phone and tap Allow USB Debugging.")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                } else if let props = state.deviceProperties {
                    HStack(spacing: 6) {
                        Text("Android \(props.androidRelease)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if props.is64BitOnly {
                            Text("arm64")
                                .font(.caption2.monospaced())
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
                        }
                        if props.isAdvancedProtectionEnabled == true {
                            Label("AAPM", systemImage: "checkmark.shield.fill")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.blue)
                        }
                    }
                } else if state.isLoadingDevice {
                    ProgressView()
                        .controlSize(.mini)
                }
            } else {
                HStack(spacing: 6) {
                    Circle()
                        .fill(Color.secondary.opacity(0.5))
                        .frame(width: 8, height: 8)
                    Text("No Device Connected")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text("Connect an unlocked Pixel / Android via USB.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func badgeCount(for section: SidebarSection) -> Int? {
        switch section {
        case .gitRepos: return state.gitApps.count
        case .installed: return state.installedPackages.count
        default: return nil
        }
    }
}
