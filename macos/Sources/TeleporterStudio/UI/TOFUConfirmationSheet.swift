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
                        HStack(spacing: 6) {
                            Text(packageName).font(.caption.monospaced()).textSelection(.enabled)
                            CopyButton(text: packageName, label: "package ID", iconOnly: true)
                        }
                    }
                    LabeledContent("Version") {
                        Text("v\(versionName) (code \(versionCode))").font(.caption.monospaced())
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        let formattedSha = CertificateFingerprint.formatColonSeparated(signerSha256)
                        HStack(spacing: 6) {
                            Text("Signing Certificate SHA-256:")
                                .font(.caption.weight(.semibold))
                            CopyButton(text: formattedSha, label: "fingerprint", iconOnly: true)
                        }
                        Text(formattedSha)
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
                // Not the default action: pressing Return must not trust a signer nobody has looked at.
                Button("Trust, Pin & Install", action: onApprove)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
