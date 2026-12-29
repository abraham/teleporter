import SwiftUI
import TeleporterCore

/// Presents structured `ErrorDiagnostic` feedback with clear recovery steps and contextual action buttons.
struct ErrorDiagnosticSheet: View {
    let diagnostic: ErrorDiagnostic
    let deviceName: String?
    let onOpenUSBGuide: () -> Void
    let onUninstallAndReinstall: (String) -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(diagnostic.title, systemImage: "exclamationmark.triangle.fill")
                .font(.title3.bold())
                .foregroundStyle(.orange)

            if let deviceName {
                Label(deviceName, systemImage: "smartphone")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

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
                        CopyButton(
                            text: command,
                            label: label,
                            copiedLabel: "Copied!",
                            prominent: true,
                            controlSize: .regular
                        )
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
