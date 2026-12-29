import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct AddFDroidRepoSheet: View {
    @Bindable var fdroid: FDroidCatalogStore
    @Environment(\.dismiss) private var dismiss

    @LocalState private var name = ""
    @LocalState private var url = ""
    @LocalState private var fingerprint = ""
    @LocalState private var saveState: AsyncLoadState<Void> = .initial

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add F-Droid Repository")
                .font(.title3.bold())

            Form {
                TextField("Name (e.g. IzzyOnDroid)", text: $name)
                TextField("HTTPS Repository URL", text: $url)
                TextField("Pinned Signing Certificate SHA-256 (64 hex chars)", text: $fingerprint)
            }
            .formStyle(.grouped)

            if let errorText = saveState.errorMessage {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                if saveState.isLoading {
                    ProgressView().controlSize(.small)
                }
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(saveState.isLoading)
                Button("Add Repository") {
                    saveState.beginLoading()
                    Task {
                        do {
                            try await fdroid.addRepo(name: name, url: url, fingerprint: fingerprint)
                            saveState.succeed(())
                            dismiss()
                        } catch {
                            saveState.fail("\(error)")
                        }
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(saveState.isLoading || url.trimmingCharacters(in: .whitespaces).isEmpty || fingerprint.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
        .interactiveDismissDisabled(saveState.isLoading)
    }
}
