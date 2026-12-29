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
            Label("Trust This App's Signer?", systemImage: "checkmark.shield")
                .font(.title3.bold())

            Text("Teleporter hasn't recorded who signs \(displayName) yet. If you trust this signing certificate, Teleporter will only accept updates signed with it. If the developer publishes a fingerprint, compare it first.")
                .font(.callout)
                .foregroundStyle(.secondary)

            GroupBox {
                VStack(alignment: .leading, spacing: 8) {
                    LabeledContent("Package ID") {
                        HStack(spacing: 6) {
                            Text(packageName).font(.callout.monospaced()).textSelection(.enabled)
                            CopyButton(text: packageName, label: "package ID", iconOnly: true)
                        }
                    }
                    LabeledContent("Version") {
                        Text("v\(versionName) (code \(versionCode))").font(.callout.monospaced())
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        let formattedSha = CertificateFingerprint.formatColonSeparated(signerSha256)
                        HStack(spacing: 6) {
                            Text("Signing Certificate (SHA-256, scheme v\(signingSchemeVersion))")
                                .font(.callout.weight(.semibold))
                            CopyButton(text: formattedSha, label: "fingerprint", iconOnly: true)
                        }
                        Text(formattedSha)
                            .font(.callout.monospaced())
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
                Button("Trust & Install", action: onApprove)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}
