import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// Reusable GitHub PAT form controls shared between `SourcesSettingsView` and `PreferencesSettingsView`.
struct GitHubTokenSettingsContent: View {
    let hasToken: Bool
    let onSaveToken: (String) -> Void
    var roundedBorder: Bool = false

    @LocalState private var tokenInput = ""

    var body: some View {
        Text("Stored securely in macOS Keychain. Raises GitHub API quota from 60 to 5,000 requests/hour and enables private repositories.")
            .font(.caption)
            .foregroundStyle(.secondary)
        HStack {
            if roundedBorder {
                tokenField.textFieldStyle(.roundedBorder)
            } else {
                tokenField
            }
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

    private var tokenField: some View {
        SecureField(
            hasToken ? "Token saved in Keychain (enter new to replace)" : "ghp_…",
            text: $tokenInput
        )
    }
}

/// Reusable Teleporter Companion release source field shared between Settings views.
struct CompanionSourceSettingsContent: View {
    @Binding var companionRepoSlug: String
    var roundedBorder: Bool = false

    var body: some View {
        if roundedBorder {
            Text("Teleporter Studio fetches and updates Teleporter Companion APKs directly from GitHub Releases.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextField("owner/repo (e.g. abraham/teleporter)", text: $companionRepoSlug)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
        } else {
            TextField("GitHub Repo (owner/repo)", text: $companionRepoSlug)
                .font(.body.monospaced())
            Text("Teleporter Studio fetches and updates Teleporter Companion APKs directly from GitHub Releases.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

/// Reusable ADB binary path display & override field shared between Settings views.
struct ADBBinarySettingsContent: View {
    let resolvedADBPath: String?
    @Binding var adbOverridePath: String
    var roundedBorder: Bool = false

    var body: some View {
        LabeledContent("Resolved Path") {
            Text(resolvedADBPath ?? "Not found")
                .font(.caption.monospaced())
                .foregroundStyle(resolvedADBPath == nil ? .orange : .secondary)
        }
        if roundedBorder {
            TextField("Optional custom adb path override", text: $adbOverridePath)
                .textFieldStyle(.roundedBorder)
                .font(.caption.monospaced())
        } else {
            TextField("Custom adb path override", text: $adbOverridePath)
                .font(.body.monospaced())
        }
    }
}

/// Reusable ignored-package row shared between `SourcesSettingsView` and `UpdatesView`.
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
