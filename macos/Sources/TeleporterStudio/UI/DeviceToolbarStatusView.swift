import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// Compact toolbar pill showing the active Android device & USB readiness state,
/// opening a popover with device switching, Companion sync/update, and USB setup actions.
struct DeviceToolbarStatusView: View {
    @Bindable var state: AppState
    @LocalState private var showingPopover = false

    private var device: DeviceStore { state.device }
    private var readiness: USBReadinessState { device.usbReadiness }

    private var isBusy: Bool {
        device.isLoadingDevice || device.isSyncingCompanion || device.isInstallingCompanion
    }

    private var hasCompanionUpdate: Bool {
        if case .updateAvailable = device.companionAvailability {
            return true
        }
        return false
    }

    var body: some View {
        Button {
            showingPopover.toggle()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(statusDotColor)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(device.statusHeadline)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)

                if isBusy {
                    ProgressView()
                        .controlSize(.mini)
                } else if hasCompanionUpdate {
                    Image(systemName: "arrow.down.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                }

                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityLabel("Android Device: \(device.statusHeadline)")
        .help("Inspect connected Android device, switch devices, or sync Teleporter Companion")
        .popover(isPresented: $showingPopover, arrowEdge: .bottom) {
            DeviceStatusPopoverContent(
                state: state,
                onDismiss: { showingPopover = false }
            )
        }
    }

    private var statusDotColor: Color {
        switch readiness {
        case .ready: return .green
        case .adbMissing, .unauthorized, .offline, .noPermissions: return .orange
        case .noDeviceConnected: return .secondary.opacity(0.5)
        }
    }
}

private struct DeviceStatusPopoverContent: View {
    @Bindable var state: AppState
    let onDismiss: () -> Void

    var body: some View {
        @Bindable var device = state.device
        let readiness = device.usbReadiness

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Circle()
                    .fill(statusDotColor(for: readiness))
                    .frame(width: 9, height: 9)
                if device.connectedDevices.count > 1 {
                    Picker("Device", selection: $device.selectedDeviceSerial) {
                        ForEach(device.connectedDevices) { dev in
                            Text(pickerLabel(for: dev)).tag(Optional(dev.serial))
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                } else {
                    Text(readiness.headline)
                        .font(.headline)
                        .lineLimit(1)
                }
                Spacer()
            }

            if case let .ready(_, props) = readiness {
                if let props {
                    HStack(spacing: 6) {
                        Text("Android \(props.androidRelease)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if props.is64BitOnly {
                            StatusBadge.abi("arm64")
                        }
                        if props.isAdvancedProtectionEnabled == true {
                            StatusBadge(text: "AAPM", systemImage: "checkmark.shield.fill", tint: .blue)
                        }
                    }

                    if let inspectError = device.deviceInspectionState.errorMessage {
                        AsyncErrorBanner(message: inspectError) {
                            Task { await device.refreshSelectedDeviceDetails() }
                        }
                    }

                    Divider()

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Teleporter Companion")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)

                        HStack(spacing: 8) {
                            if device.companionPing != nil {
                                Button(device.isSyncingCompanion ? "Syncing…" : "Sync Companion") {
                                    Task { await device.syncWithCompanion() }
                                }
                                .controlSize(.small)
                                .disabled(device.isSyncingCompanion || device.isInstallingCompanion)

                                if case .updateAvailable = device.companionAvailability {
                                    Button(device.isInstallingCompanion ? "Updating…" : "Update Companion") {
                                        Task { await device.installOrUpdateCompanionApp() }
                                    }
                                    .controlSize(.small)
                                    .buttonStyle(.borderedProminent)
                                    .disabled(device.isInstallingCompanion)
                                } else if device.companionAvailabilityState.isLoading {
                                    ProgressView().controlSize(.small)
                                }
                            } else {
                                Button(device.isInstallingCompanion ? "Installing…" : "Install Companion") {
                                    Task { await device.installOrUpdateCompanionApp() }
                                }
                                .controlSize(.small)
                                .buttonStyle(.borderedProminent)
                                .disabled(device.isInstallingCompanion)
                            }
                        }

                        if let syncError = device.companionSyncState.errorMessage {
                            Text(syncError)
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .lineLimit(3)
                        } else if let availError = device.companionAvailabilityState.errorMessage {
                            Text(availError)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(3)
                        }

                        if let stage = state.device.activeInstallStages[CompanionInstallerService.trackedAppId] {
                            InstallStageProgressView(stage: stage)
                        }
                    }
                } else {
                    switch device.deviceInspectionState {
                    case .loading:
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Inspecting device…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    case let .error(message, _):
                        AsyncErrorBanner(message: message) {
                            Task { await device.refreshSelectedDeviceDetails() }
                        }
                    case .initial, .success:
                        Button("Inspect Device") {
                            Task { await device.refreshSelectedDeviceDetails() }
                        }
                        .controlSize(.small)
                    }
                }
            } else {
                Text(readiness.guidance)
                    .font(.caption)
                    .foregroundStyle(readiness == .adbMissing ? .orange : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            HStack {
                Button("USB Setup Guide…") {
                    onDismiss()
                    state.alerts.showingUSBOnboarding = true
                }
                .controlSize(.small)

                Spacer()

                if readiness.isReady {
                    Button {
                        Task { await device.refreshSelectedDeviceDetails() }
                    } label: {
                        Label("Refresh", systemImage: "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .disabled(device.isLoadingDevice)
                } else {
                    Button("Re-check ADB") {
                        device.refreshADBPath()
                        device.startMonitoringDevices()
                    }
                    .controlSize(.small)
                }
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    private func pickerLabel(for connected: ADBDevice) -> String {
        guard let session = state.device.readySession(serial: connected.serial) else {
            return "\(connected.displayName) — not ready"
        }
        let updateCount = session.report.eligibleUpdates.count
        guard updateCount > 0 else { return session.displayName }
        return "\(session.displayName) — \(updateCount) update\(updateCount == 1 ? "" : "s")"
    }

    private func statusDotColor(for readiness: USBReadinessState) -> Color {
        switch readiness {
        case .ready: return .green
        case .adbMissing, .unauthorized, .offline, .noPermissions: return .orange
        case .noDeviceConnected: return .secondary.opacity(0.5)
        }
    }
}
