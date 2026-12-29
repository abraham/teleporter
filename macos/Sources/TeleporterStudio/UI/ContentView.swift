import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct ContentView: View {
    @Bindable var state: AppState
    @LocalState private var selectedSourceItem: SourceSelection? = .fdroidRepo(AppState.officialFDroidRepo.id)

    var body: some View {
        @Bindable var alerts = state.alerts
        @Bindable var gitRepos = state.gitRepos

        NavigationSplitView {
            SidebarView(state: state)
                .navigationSplitViewColumnWidth(min: 195, ideal: 220, max: 260)
        } content: {
            contentColumn
                .navigationSplitViewColumnWidth(min: 300, ideal: 360)
        } detail: {
            detailColumn
        }
        .toolbar {
            ToolbarItem(placement: .status) {
                DeviceToolbarStatusView(state: state)
            }
        }
        .overlay(alignment: .bottom) {
            if let message = alerts.errorMessage ?? alerts.statusMessage {
                FloatingToastBanner(
                    message: message,
                    isError: alerts.errorMessage != nil,
                    onDismiss: { alerts.dismissBanner() }
                )
                .padding(.bottom, 16)
                .padding(.horizontal, 20)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.snappy(duration: 0.22), value: alerts.errorMessage ?? alerts.statusMessage)
        .sheet(
            item: $alerts.pendingTOFURequest,
            onDismiss: { alerts.promoteNextTOFURequestIfNeeded() }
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
        .sheet(isPresented: $gitRepos.showingAddSheet) {
            AddGitRepoSheet(state: state)
        }
        .sheet(isPresented: $alerts.showingUSBOnboarding) {
            USBOnboardingSheet(device: state.device)
        }
        .sheet(item: $alerts.activeDiagnostic) { diagnostic in
            ErrorDiagnosticSheet(
                diagnostic: diagnostic,
                deviceName: alerts.diagnosticDeviceName,
                onOpenUSBGuide: { alerts.showingUSBOnboarding = true },
                onUninstallAndReinstall: { pkg in
                    Task { await state.performUninstallAndReinstall(packageName: pkg) }
                },
                onDismiss: { alerts.clearDiagnostic() }
            )
        }
        .confirmationDialog(
            "Uninstall \(alerts.pendingUninstall?.packageName ?? "App")?",
            isPresented: Binding(
                get: { alerts.pendingUninstall != nil },
                set: { if !$0 { alerts.pendingUninstall = nil } }
            ),
            titleVisibility: .visible,
            presenting: alerts.pendingUninstall
        ) { pending in
            Button("Uninstall (Erases App Data)", role: .destructive) {
                Task { await state.uninstallPackage(pending.packageName, deviceSerial: pending.deviceSerial) }
            }
            Button("Cancel", role: .cancel) {}
        } message: { pending in
            Text("Uninstalling this app from \(pending.deviceName) will permanently delete its local data.")
        }
        .confirmationDialog(
            "Remove \(alerts.pendingSourceRemoval?.name ?? "Repository")?",
            isPresented: Binding(
                get: { alerts.pendingSourceRemoval != nil },
                set: { if !$0 { alerts.pendingSourceRemoval = nil } }
            ),
            titleVisibility: .visible,
            presenting: alerts.pendingSourceRemoval
        ) { source in
            Button("Remove Repository", role: .destructive) { remove(source) }
            Button("Cancel", role: .cancel) {}
        } message: { source in
            Text(Self.removalMessage(for: source))
        }
        .frame(minWidth: 960, minHeight: 620)
        .onAppear {
            state.device.startMonitoringDevices()
        }
    }

    private func remove(_ source: PendingSourceRemoval) {
        if case let .fdroidRepo(id, _) = source, selectedSourceItem == .fdroidRepo(id) {
            selectedSourceItem = .fdroidRepo(AppState.officialFDroidRepo.id)
        }
        state.removeSource(source)
    }

    private static func removalMessage(for source: PendingSourceRemoval) -> String {
        switch source {
        case .fdroidRepo:
            "Its apps will leave the catalog and stop getting updates from it. Apps already on your phone stay installed."
        case .gitRepo:
            "Teleporter will stop checking it for updates and forget its pinned signing certificate. The app stays installed on your phone."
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
            SourcesListView(state: state, selection: $selectedSourceItem)
                .navigationTitle("Sources")
        }
    }

    @ViewBuilder
    private var detailColumn: some View {
        switch state.selectedSection {
        case .fdroidCatalog:
            if let app = state.fdroid.selectedApp {
                FDroidAppDetailView(state: state, app: app)
            } else {
                ContentUnavailableView(
                    "Select an F-Droid App",
                    systemImage: "square.grid.2x2",
                    description: Text("Choose an app from the catalog to inspect versions, signing fingerprints, and release notes.")
                )
            }
        case .gitRepos:
            if let app = state.gitRepos.selectedApp {
                GitAppDetailView(state: state, app: app)
            } else {
                ContentUnavailableView(
                    "Select a Git Repository",
                    systemImage: "shippingbox",
                    description: Text("Choose a tracked GitHub repository to view Markdown release notes and pick a compatible APK asset.")
                )
            }
        case .updates:
            if let update = state.updates.selectedUpdate {
                UpdateDetailView(state: state, update: update)
            } else {
                ContentUnavailableView(
                    "Updates",
                    systemImage: "arrow.down.circle",
                    description: Text("Select an update to read release notes, or click Update All to install every eligible update over USB.")
                )
            }
        case .installed:
            if let pkg = state.device.selectedInstalledPackage {
                InstalledAppDetailView(state: state, pkg: pkg)
            } else {
                ContentUnavailableView(
                    "Select an Installed App",
                    systemImage: "smartphone",
                    description: Text("Choose an app from your connected device to view its source, signing certificate, or update ignore setting.")
                )
            }
        case .sourcesSettings:
            SourceDetailView(state: state, selection: $selectedSourceItem)
        }
    }
}

