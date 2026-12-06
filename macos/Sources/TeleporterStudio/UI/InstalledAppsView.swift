import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct InstalledAppsView: View {
    @Bindable var state: AppState
    @LocalState private var showPlayStoreApps = false

    var body: some View {
        @Bindable var device = state.device
        @Bindable var installedApps = state.installedApps
        let grouped = installedApps.grouped

        Group {
            if device.selectedDevice?.state.isReady != true {
                ContentUnavailableView(
                    "No Authorized Device Connected",
                    systemImage: "iphone.slash",
                    description: Text("Connect an unlocked Android phone via USB to inspect installed apps and signing certificates.")
                )
            } else {
                AsyncStateView(
                    state: device.deviceInspectionState,
                    loadingTitle: "Loading Installed Apps…",
                    loadingSubtitle: "Reading installed packages and signing certificates over USB.",
                    errorTitle: "Could Not Inspect Device",
                    onRetry: { Task { await device.refreshSelectedDeviceDetails() } },
                    initialContent: {
                        ContentUnavailableView {
                            Label("Ready to Inspect Device", systemImage: "iphone")
                        } description: {
                            Text("Inspect the connected Android phone to list installed third-party apps and signing certificates.")
                        } actions: {
                            Button("Inspect Device") {
                                Task { await device.refreshSelectedDeviceDetails() }
                            }
                            .buttonStyle(.borderedProminent)
                        }
                    }
                ) { _ in
                    if grouped.isEmpty {
                        let isFiltered = !installedApps.filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                        ContentUnavailableView(
                            isFiltered ? "No Matching Apps" : "No Third-Party Apps Found",
                            systemImage: isFiltered ? "magnifyingglass" : "app.dashed",
                            description: Text(
                                isFiltered
                                    ? "No installed apps matched \"\(installedApps.filterText)\"."
                                    : "No third-party packages were returned by the connected device."
                            )
                        )
                    } else {
                        List(selection: $device.selectedInstalledPackageName) {
                            if !grouped.managed.isEmpty {
                                Section("Managed Apps (\(grouped.managed.count))") {
                                    ForEach(grouped.managed) { item in
                                        installedRow(for: item)
                                    }
                                }
                            }

                            if !grouped.unmanagedSideloaded.isEmpty {
                                Section("Unmanaged Sideloaded (\(grouped.unmanagedSideloaded.count))") {
                                    ForEach(grouped.unmanagedSideloaded) { item in
                                        installedRow(for: item)
                                    }
                                }
                            }

                            if !grouped.playStore.isEmpty {
                                Section {
                                    DisclosureGroup(
                                        "Google Play Apps (\(grouped.playStore.count))",
                                        isExpanded: $showPlayStoreApps
                                    ) {
                                        ForEach(grouped.playStore) { item in
                                            installedRow(for: item)
                                        }
                                    }
                                }
                            }
                        }
                        .listStyle(.inset)
                    }
                }
            }
        }
        .searchable(text: $installedApps.filterText, prompt: "Filter installed apps or sources…")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button {
                    Task { await device.refreshSelectedDeviceDetails() }
                } label: {
                    if device.isLoadingDevice {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Refresh Installed Apps", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(device.selectedDevice?.state.isReady != true || device.isLoadingDevice)
            }
        }
    }

    private func installedRow(for item: InstalledAppItem) -> some View {
        InstalledPackageRowView(
            pkg: item.package,
            displayName: item.displayName,
            source: item.source,
            isIgnored: state.updates.ignoredPackages.contains(item.package.packageName),
            onToggleIgnored: { ignored in
                state.updates.setIgnored(ignored, for: item.package.packageName)
            },
            onUninstall: {
                state.alerts.pendingUninstallPackage = item.package.packageName
            }
        )
        .tag(item.package.packageName)
    }
}

private struct InstalledPackageRowView: View {
    let pkg: InstalledPackageInfo
    let displayName: String
    let source: InstalledAppSource
    let isIgnored: Bool
    let onToggleIgnored: (Bool) -> Void
    let onUninstall: () -> Void

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(displayName)
                        .font(.headline)
                        .lineLimit(1)

                    sourceBadge

                    if isIgnored {
                        StatusBadge.ignored()
                    }
                    if pkg.isDisabled {
                        StatusBadge.disabled()
                    }
                }
                HStack(spacing: 10) {
                    if displayName != pkg.packageName {
                        Text(pkg.packageName)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text("v\(pkg.versionName) (code \(pkg.versionCode))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()

            Button("Uninstall", role: .destructive, action: onUninstall)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button(isIgnored ? "Resume Updates" : "Ignore Updates") {
                onToggleIgnored(!isIgnored)
            }
            Divider()
            Button("Uninstall…", role: .destructive, action: onUninstall)
        }
    }

    @ViewBuilder
    private var sourceBadge: some View {
        let color: Color = {
            switch source {
            case .gitHub: return .purple
            case .fdroid: return .green
            case .adbSideloaded: return .blue
            case .googlePlay, .sideloaded: return .secondary
            }
        }()
        StatusBadge.source(source.badgeLabel, tint: color)
    }
}

struct InstalledAppDetailView: View {
    @Bindable var state: AppState
    let pkg: InstalledPackageInfo

    private var source: InstalledAppSource {
        state.resolvedSource(for: pkg)
    }

    private var isIgnored: Bool {
        state.updates.ignoredPackages.contains(pkg.packageName)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(state.displayName(forPackage: pkg.packageName))
                            .font(.title.bold())
                        HStack(spacing: 6) {
                            Text(pkg.packageName)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                            CopyButton(text: pkg.packageName, label: "package ID", iconOnly: true)
                        }
                        HStack(spacing: 8) {
                            Text("v\(pkg.versionName) (code \(pkg.versionCode))")
                                .font(.subheadline.monospaced())
                            StatusBadge.source(source.badgeLabel, tint: .accentColor, size: .regular)
                            if pkg.isDisabled {
                                StatusBadge.disabled("Disabled on device", size: .regular)
                            }
                        }
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        switch source {
                        case let .fdroid(match):
                            Button("View in F-Droid") {
                                state.openInFDroidCatalog(match.app)
                            }
                        case let .gitHub(gitApp):
                            Button("View in GitHub Repos") {
                                state.openInGitRepos(gitApp)
                            }
                        case .adbSideloaded, .googlePlay, .sideloaded:
                            EmptyView()
                        }

                        Button("Uninstall", role: .destructive) {
                            state.alerts.pendingUninstallPackage = pkg.packageName
                        }
                        .disabled(state.device.selectedDevice?.state.isReady != true)
                    }
                }

                Divider()

                GroupBox("Update Tracking") {
                    Toggle(
                        "Ignore updates for this app",
                        isOn: Binding(
                            get: { isIgnored },
                            set: { state.updates.setIgnored($0, for: pkg.packageName) }
                        )
                    )
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                GroupBox("Install Provenance & Signing Certificates") {
                    VStack(alignment: .leading, spacing: 8) {
                        LabeledContent("Installer Package") {
                            Text(pkg.installerPackageName ?? "None (ADB / Direct)")
                                .font(.caption.monospaced())
                        }
                        if let initiator = pkg.initiatingPackageName {
                            LabeledContent("Initiating Package") {
                                Text(initiator)
                                    .font(.caption.monospaced())
                            }
                        }
                        if let scheme = pkg.signingSchemeVersion {
                            LabeledContent("APK Signing Scheme") {
                                Text("v\(scheme)")
                                    .font(.caption.monospaced())
                            }
                        }
                        if !pkg.signerSha256s.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Signing Certificate SHA-256")
                                    .font(.caption.weight(.semibold))
                                ForEach(pkg.signerSha256s, id: \.self) { sig in
                                    let formattedSig = CertificateFingerprint.formatColonSeparated(sig)
                                    HStack(spacing: 6) {
                                        Text(formattedSig)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                        CopyButton(text: formattedSig, label: "fingerprint", iconOnly: true)
                                    }
                                }
                            }
                        }
                        if !pkg.pastSignerSha256s.isEmpty {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Rotated Past Signers (v3 Lineage)")
                                    .font(.caption.weight(.semibold))
                                ForEach(pkg.pastSignerSha256s, id: \.self) { sig in
                                    let formattedSig = CertificateFingerprint.formatColonSeparated(sig)
                                    HStack(spacing: 6) {
                                        Text(formattedSig)
                                            .font(.caption2.monospaced())
                                            .foregroundStyle(.secondary)
                                            .textSelection(.enabled)
                                        CopyButton(text: formattedSig, label: "fingerprint", iconOnly: true)
                                    }
                                }
                            }
                        }
                    }
                    .padding(6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(20)
        }
    }
}
