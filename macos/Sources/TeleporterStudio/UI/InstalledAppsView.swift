import SwiftUI
import TeleporterCore

struct InstalledAppsView: View {
    @Bindable var state: AppState
    @LocalState private var filterText = ""

    private var filteredPackages: [InstalledPackageInfo] {
        let all = state.installedPackages.values.sorted { lhs, rhs in
            if lhs.isADBSideloaded != rhs.isADBSideloaded {
                return lhs.isADBSideloaded
            }
            return lhs.packageName < rhs.packageName
        }
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return all }
        return all.filter { $0.packageName.lowercased().contains(q) }
    }

    var body: some View {
        Group {
            if state.selectedDevice?.state.isReady != true {
                ContentUnavailableView(
                    "No Authorized Device Connected",
                    systemImage: "iphone.slash",
                    description: Text("Connect an unlocked Android phone via USB to inspect installed apps and signing certificates.")
                )
            } else if filteredPackages.isEmpty {
                ContentUnavailableView(
                    "No Third-Party Apps Found",
                    systemImage: "app.dashed",
                    description: Text("No matching third-party packages were returned by the connected device.")
                )
            } else {
                List(filteredPackages) { pkg in
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 6) {
                                Text(pkg.packageName)
                                    .font(.headline.monospaced())
                                if pkg.isADBSideloaded {
                                    Text("ADB Sideloaded")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.blue)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Color.blue.opacity(0.14), in: Capsule())
                                } else if pkg.installerPackageName == "com.android.vending" {
                                    Text("Google Play")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            HStack(spacing: 10) {
                                Text("v\(pkg.versionName) (code \(pkg.versionCode))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                if let sig = pkg.signerSha256s.first {
                                    Text("SHA-256: \(sig.prefix(16))…")
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Spacer()

                        Button("Uninstall", role: .destructive) {
                            Task { await state.uninstallPackage(pkg.packageName) }
                        }
                        .controlSize(.small)
                    }
                    .padding(.vertical, 2)
                }
                .listStyle(.inset)
            }
        }
        .searchable(text: $filterText, prompt: "Filter installed packages…")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await state.refreshSelectedDeviceDetails() }
                } label: {
                    Label("Refresh Installed Apps", systemImage: "arrow.clockwise")
                }
                .disabled(state.selectedDevice?.state.isReady != true || state.isLoadingDevice)
            }
        }
    }
}
