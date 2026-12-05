import SwiftUI
import TeleporterCore

/// Displayed before first-time installation of an unpinned GitHub release APK so the user can
/// verify and approve the inspected package ID & signing certificate SHA-256 (TOFU).
struct TOFUConfirmationSheet: View {
    let displayName: String
    let packageName: String
    let versionName: String
    let versionCode: Int64
    let signerSha256: String
    let signingSchemeVersion: Int
    let onApprove: () -> Void
    let onCancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Verify & Pin APK Signing Certificate", systemImage: "checkmark.shield")
                .font(.title3.bold())

            Text("First-time install of \(displayName). Teleporter inspected the downloaded APK locally (Scheme v\(signingSchemeVersion)) and will pin this signing key for all future updates:")
                .font(.callout)
                .foregroundStyle(.secondary)

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Package ID") {
                        Text(packageName).font(.caption.monospaced()).textSelection(.enabled)
                    }
                    LabeledContent("Version") {
                        Text("v\(versionName) (code \(versionCode))").font(.caption.monospaced())
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Signing Certificate SHA-256:")
                            .font(.caption.weight(.semibold))
                        Text(CertificateFingerprint.formatColonSeparated(signerSha256))
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                }
                .padding(6)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button("Trust, Pin & Install", action: onApprove)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
