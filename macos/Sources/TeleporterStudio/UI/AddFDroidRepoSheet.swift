import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct AddFDroidRepoSheet: View {
    @Bindable var fdroid: FDroidCatalogStore
    @Environment(\.dismiss) private var dismiss

    @LocalState private var name = ""
    @LocalState private var url = ""
    @LocalState private var fingerprint = ""
    @LocalState private var errorText: String?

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

            if let errorText {
                Text(errorText)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Add Repository") {
                    do {
                        try fdroid.addRepo(name: name, url: url, fingerprint: fingerprint)
                        dismiss()
                    } catch {
                        errorText = "\(error)"
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(url.trimmingCharacters(in: .whitespaces).isEmpty || fingerprint.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}
