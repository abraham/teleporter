import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// GitHub PAT form controls for the native macOS Settings window.
struct GitHubTokenSettingsContent: View {
    let hasToken: Bool
    let onSaveToken: (String) -> Void

    @LocalState private var tokenInput = ""

    var body: some View {
        Text("Stored securely in macOS Keychain. Raises GitHub API quota from 60 to 5,000 requests/hour and enables private repositories.")
            .font(.caption)
            .foregroundStyle(.secondary)
        HStack {
            SecureField(
                hasToken ? "Token saved in Keychain (enter new to replace)" : "ghp_…",
                text: $tokenInput
            )
            Button("Save") {
                onSaveToken(tokenInput)
                tokenInput = ""
            }
            .disabled(tokenInput.trimmingCharacters(in: .whitespaces).isEmpty)
            if hasToken {
                Button("Remove", role: .destructive) {
                    onSaveToken("")
                }
            }
        }
    }
}

/// Teleporter Companion release source field for the native macOS Settings window.
struct CompanionSourceSettingsContent: View {
    @Binding var companionRepoSlug: String

    var body: some View {
        TextField("GitHub Repo (owner/repo)", text: $companionRepoSlug)
            .font(.body.monospaced())
        Text("Teleporter Studio fetches and updates Teleporter Companion APKs directly from GitHub Releases.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

/// ADB binary path display & override field for the native macOS Settings window.
struct ADBBinarySettingsContent: View {
    let resolvedADBPath: String?
    @Binding var adbOverridePath: String
    var onRecheckADB: (() -> Void)? = nil
    var onRestartADB: (() -> Void)? = nil

    var body: some View {
        LabeledContent("Resolved Path") {
            Text(resolvedADBPath ?? "Not found")
                .font(.caption.monospaced())
                .foregroundStyle(resolvedADBPath == nil ? .orange : .secondary)
        }
        TextField("Custom adb path override", text: $adbOverridePath)
            .font(.body.monospaced())
        if onRecheckADB != nil || onRestartADB != nil {
            HStack {
                if let onRecheckADB {
                    Button("Re-check ADB", action: onRecheckADB)
                }
                if let onRestartADB {
                    Button("Restart ADB Server", action: onRestartADB)
                        .disabled(resolvedADBPath == nil)
                }
            }
        }
    }
}

/// Reusable ignored-package row shared between `SourcesListView`/`SourceDetailView` and `UpdatesView`.
struct IgnoredPackageRowView: View {
    let packageName: String
    let displayName: String
    let onResume: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(displayName)
                    .font(.subheadline.weight(.medium))
                if displayName != packageName {
                    Text(packageName)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button("Resume Updates", action: onResume)
                .controlSize(.small)
        }
    }
}
