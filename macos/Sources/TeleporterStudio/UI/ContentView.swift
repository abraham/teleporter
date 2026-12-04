import SwiftUI
import TeleporterCore

struct ContentView: View {
    @Bindable var state: AppState

    var body: some View {
        NavigationSplitView {
            SidebarView(state: state)
                .navigationSplitViewColumnWidth(min: 210, ideal: 235, max: 280)
        } content: {
            contentColumn
                .navigationSplitViewColumnWidth(min: 300, ideal: 360)
        } detail: {
            detailColumn
        }
        .safeAreaInset(edge: .bottom) {
            if let message = state.errorMessage ?? state.statusMessage {
                HStack(spacing: 8) {
                    Image(systemName: state.errorMessage != nil ? "exclamationmark.triangle.fill" : "info.circle")
                        .foregroundStyle(state.errorMessage != nil ? .orange : .secondary)
                    Text(message)
                        .font(.caption)
                        .lineLimit(1)
                    Spacer()
                    Button("Dismiss") {
                        state.errorMessage = nil
                        state.statusMessage = nil
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.bar)
            }
        }
        .sheet(
            item: $state.pendingTOFURequest,
            onDismiss: { state.promoteNextTOFURequestIfNeeded() }
        ) { request in
            TOFUConfirmationSheet(
                displayName: request.displayName,
                packageName: request.packageName,
                versionName: request.versionName,
                versionCode: request.versionCode,
                signerSha256: request.signerSha256,
                signingSchemeVersion: request.signingSchemeVersion,
                onApprove: { request.resolve(true) },
                onCancel: { request.resolve(false) }
            )
            .interactiveDismissDisabled(true)
        }
        .sheet(isPresented: $state.showingAddGitRepoSheet) {
            AddGitRepoSheet(state: state)
        }
        .sheet(isPresented: $state.showingUSBOnboarding) {
            USBOnboardingSheet(state: state)
        }
        .sheet(item: $state.activeDiagnostic) { diagnostic in
            ErrorDiagnosticSheet(
                diagnostic: diagnostic,
                onOpenUSBGuide: { state.showingUSBOnboarding = true },
                onUninstallAndReinstall: { pkg in
                    Task { await state.performUninstallAndReinstall(packageName: pkg) }
                },
                onDismiss: { state.activeDiagnostic = nil }
            )
        }
        .confirmationDialog(
            "Uninstall \(state.pendingUninstallPackage ?? "App")?",
            isPresented: Binding(
                get: { state.pendingUninstallPackage != nil },
                set: { if !$0 { state.pendingUninstallPackage = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let pkg = state.pendingUninstallPackage {
                Button("Uninstall (Erases App Data)", role: .destructive) {
                    state.pendingUninstallPackage = nil
                    Task { await state.uninstallPackage(pkg) }
                }
            }
            Button("Cancel", role: .cancel) {
                state.pendingUninstallPackage = nil
            }
        } message: {
            Text("Uninstalling this app from your Android device will permanently delete its local data.")
        }
        .frame(minWidth: 960, minHeight: 620)
        .onAppear {
            state.startMonitoringDevices()
        }
    }

    @ViewBuilder
    private var contentColumn: some View {
        switch state.selectedSection {
        case .updates:
            UpdatesListView(state: state)
                .navigationTitle("Updates")
        case .fdroidCatalog:
            FDroidCatalogListView(state: state)
                .navigationTitle("F-Droid Catalog")
        case .gitRepos:
            GitReposListView(state: state)
                .navigationTitle("GitHub / Git Repos")
        case .installed:
            InstalledAppsView(state: state)
                .navigationTitle("Installed Apps")
        case .sourcesSettings:
            SourcesSettingsView(state: state)
                .navigationTitle("Sources & Settings")
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        switch state.selectedSection {
        case .fdroidCatalog:
            if let app = state.selectedFDroidApp {
                FDroidAppDetailView(state: state, app: app)
            } else {
                ContentUnavailableView(
                    "Select an F-Droid App",
                    systemImage: "square.grid.2x2",
                    description: Text("Choose an app from the catalog to inspect versions, signing fingerprints, and release notes.")
                )
            }
        case .gitRepos:
            if let app = state.selectedGitApp {
                GitAppDetailView(state: state, app: app)
            } else {
                ContentUnavailableView(
                    "Select a Git Repository",
                    systemImage: "shippingbox",
                    description: Text("Choose a tracked GitHub repository to view Markdown release notes and pick a compatible APK asset.")
                )
            }
        case .updates:
            if let update = state.selectedUpdate {
                UpdateDetailView(state: state, update: update)
            } else {
                ContentUnavailableView(
                    "Updates",
                    systemImage: "arrow.down.circle",
                    description: Text("Select an update to read release notes, or click Update All to install every eligible update over USB.")
                )
            }
        case .installed:
            if let pkg = state.selectedInstalledPackage {
                InstalledAppDetailView(state: state, pkg: pkg)
            } else {
                ContentUnavailableView(
                    "Select an Installed App",
                    systemImage: "iphone",
                    description: Text("Choose an app from your connected device to view its source, signing certificate, or update ignore setting.")
                )
            }
        case .sourcesSettings:
            ContentUnavailableView(
                state.selectedSection.rawValue,
                systemImage: state.selectedSection.systemImage,
                description: Text("Manage F-Droid repositories, ignored packages, GitHub credentials, and ADB settings.")
            )
        }
    }
}

