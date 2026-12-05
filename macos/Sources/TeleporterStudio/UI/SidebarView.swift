import SwiftUI
import TeleporterCore
import TeleporterPresentation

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
        @Bindable var device = state.device
        let readiness = device.usbReadiness

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor(for: readiness))
                    .frame(width: 8, height: 8)
                if device.connectedDevices.count > 1 {
                    Picker("Device", selection: $device.selectedDeviceSerial) {
                        ForEach(device.connectedDevices) { dev in
                            Text(dev.displayName).tag(Optional(dev.serial))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                } else {
                    Text(readiness.headline)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                }
            }

            if case let .ready(_, props) = readiness {
                if let props {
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

                    if let inspectError = device.deviceInspectionState.errorMessage {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                            Text(inspectError)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        }
                        Button("Retry Inspection") {
                            Task { await device.refreshSelectedDeviceDetails() }
                        }
                        .controlSize(.mini)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            if device.companionPing != nil {
                                Button(device.isSyncingCompanion ? "Syncing…" : "Sync Companion") {
                                    Task { await device.syncWithCompanion() }
                                }
                                .controlSize(.mini)
                                .disabled(device.isSyncingCompanion || device.isInstallingCompanion)

                                if case .updateAvailable = device.companionAvailability {
                                    Button(device.isInstallingCompanion ? "Updating…" : "Update Companion") {
                                        Task { await device.installOrUpdateCompanionApp() }
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.borderedProminent)
                                    .disabled(device.isInstallingCompanion)
                                } else if device.companionAvailabilityState.isLoading {
                                    ProgressView().controlSize(.mini)
                                }
                            } else {
                                Button(device.isInstallingCompanion ? "Installing…" : "Install Companion") {
                                    Task { await device.installOrUpdateCompanionApp() }
                                }
                                .controlSize(.mini)
                                .buttonStyle(.borderedProminent)
                                .disabled(device.isInstallingCompanion)
                            }
                        }

                        if let syncError = device.companionSyncState.errorMessage {
                            Text(syncError)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(2)
                        } else if let availError = device.companionAvailabilityState.errorMessage {
                            Text(availError)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }

                        if let stage = state.alerts.activeInstallStages[CompanionInstallerService.trackedAppId] {
                            InstallStageProgressView(stage: stage)
                        }
                    }
                    .padding(.top, 2)
                } else {
                    switch device.deviceInspectionState {
                    case .loading:
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Inspecting device…")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    case let .error(message, _):
                        Text(message)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .lineLimit(3)
                        Button("Retry") {
                            Task { await device.refreshSelectedDeviceDetails() }
                        }
                        .controlSize(.mini)
                    case .initial, .success:
                        Button("Inspect Device") {
                            Task { await device.refreshSelectedDeviceDetails() }
                        }
                        .controlSize(.mini)
                    }
                }
            } else {
                Text(readiness.guidance)
                    .font(.caption2)
                    .foregroundStyle(readiness == .adbMissing ? .orange : .secondary)
                    .lineLimit(3)

                Button("USB Setup Guide…") {
                    state.alerts.showingUSBOnboarding = true
                }
                .controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
    }

    private func statusDotColor(for readiness: USBReadinessState) -> Color {
        switch readiness {
        case .ready: return .green
        case .adbMissing, .unauthorized, .offline, .noPermissions: return .orange
        case .noDeviceConnected: return .secondary.opacity(0.5)
        }
    }

    private func badgeCount(for section: SidebarSection) -> Int? {
        switch section {
        case .updates: return state.updates.report.eligibleUpdates.count
        case .gitRepos: return state.gitRepos.apps.count
        case .installed: return state.device.installedPackages.count
        default: return nil
        }
    }
}
