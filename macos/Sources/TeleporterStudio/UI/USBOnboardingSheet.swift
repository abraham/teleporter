import AppKit
import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// Live, step-by-step USB Debugging + Google Advanced Protection onboarding guide.
/// Each step updates automatically as `adb track-devices` detects the phone and authorization.
struct USBOnboardingSheet: View {
    @Bindable var device: DeviceStore
    @Environment(\.dismiss) private var dismiss

    @LocalState private var copiedCommand: String?

    var body: some View {
        let readiness = device.usbReadiness
        let steps = USBReadinessEvaluator.onboardingSteps(for: readiness)

        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: readiness.isReady ? "checkmark.circle.fill" : "cable.connector")
                    .font(.title2)
                    .foregroundStyle(readiness.isReady ? .green : Color.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text("USB Debugging Setup")
                        .font(.title3.bold())
                    Text(readiness.headline)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            Text(readiness.guidance)
                .font(.callout)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    (readiness.isReady ? Color.green : Color.accentColor).opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 8)
                )

            VStack(alignment: .leading, spacing: 10) {
                ForEach(steps) { step in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: step.isCompleted ? "checkmark.circle.fill" : (step.isCurrent ? "arrow.right.circle.fill" : "circle"))
                            .foregroundStyle(step.isCompleted ? .green : (step.isCurrent ? Color.accentColor : .secondary))
                            .font(.title3)

                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(step.id). \(step.title)")
                                .font(.headline)
                            Text(step.detail)
                                .font(.caption)
                                .foregroundStyle(.secondary)

                            if let cmd = step.commandToCopy {
                                HStack(spacing: 8) {
                                    Text(cmd)
                                        .font(.caption.monospaced())
                                        .textSelection(.enabled)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 4)
                                        .background(Color.secondary.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))

                                    Button(copiedCommand == cmd ? "Copied!" : "Copy") {
                                        NSPasteboard.general.clearContents()
                                        NSPasteboard.general.setString(cmd, forType: .string)
                                        copiedCommand = cmd
                                    }
                                    .controlSize(.small)
                                }
                                .padding(.top, 2)
                            }
                        }
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        step.isCurrent ? Color.accentColor.opacity(0.06) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 8)
                    )
                }
            }

            Divider()

            HStack {
                Button("Re-check ADB") {
                    device.refreshADBPath()
                    device.startMonitoringDevices()
                }
                Button("Restart ADB Server") {
                    Task { await device.restartADBServer() }
                }
                .disabled(device.resolvedADBPath == nil)

                Spacer()

                Button(readiness.isReady ? "Done" : "Close") {
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 560)
    }
}

/// Presents structured `ErrorDiagnostic` feedback with clear recovery steps and contextual action buttons.
struct ErrorDiagnosticSheet: View {
    let diagnostic: ErrorDiagnostic
    let onOpenUSBGuide: () -> Void
    let onUninstallAndReinstall: (String) -> Void
    let onDismiss: () -> Void

    @LocalState private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(diagnostic.title, systemImage: "exclamationmark.triangle.fill")
                .font(.title3.bold())
                .foregroundStyle(.orange)

            Text(diagnostic.message)
                .font(.body)
                .textSelection(.enabled)

            if !diagnostic.recoverySteps.isEmpty {
                GroupBox("How to Resolve") {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(diagnostic.recoverySteps.enumerated()), id: \.offset) { _, step in
                            HStack(alignment: .top, spacing: 6) {
                                Text("•").foregroundStyle(.secondary)
                                Text(step).font(.callout)
                            }
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }

            HStack {
                if let action = diagnostic.recoveryAction {
                    switch action {
                    case .openUSBSetupGuide:
                        Button("Open USB Setup Guide") {
                            onDismiss()
                            onOpenUSBGuide()
                        }
                        .buttonStyle(.borderedProminent)
                    case let .copyCommand(label, command):
                        Button(copied ? "Copied!" : label) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(command, forType: .string)
                            copied = true
                        }
                        .buttonStyle(.borderedProminent)
                    case let .uninstallAndReinstall(packageName):
                        Button("Uninstall & Reinstall (Erases App Data)", role: .destructive) {
                            onDismiss()
                            onUninstallAndReinstall(packageName)
                        }
                    }
                }

                Spacer()

                Button("Dismiss", action: onDismiss)
                    .keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
