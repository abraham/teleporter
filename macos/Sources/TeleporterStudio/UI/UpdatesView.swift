import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct UpdatesListView: View {
    @Bindable var state: AppState

    var body: some View {
        @Bindable var updates = state.updates

        updatesContent
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaBar(edge: .top, spacing: 0) {
                updateAllHeaderBar
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
            }
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        Task { await state.refreshAllSourcesAndDevice() }
                    } label: {
                        if state.isRefreshingAll {
                            ProgressView().controlSize(.small)
                        } else {
                            Label("Refresh All", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(state.isRefreshingAll)
                    .accessibilityLabel(
                        state.isRefreshingAll
                            ? "Refreshing All Sources and Device"
                            : "Refresh All"
                    )
                    .help("Sync F-Droid, check GitHub releases, and refresh installed apps")
                }
            }
    }

    @ViewBuilder
    private var updatesContent: some View {
        @Bindable var updates = state.updates
        let inspectionState = state.device.deviceInspectionState
        let reportState = updates.reportState

        if state.device.selectedDevice?.state.isReady != true {
            ContentUnavailableView {
                Label("Connect Device to Check Updates", systemImage: "cable.connector.slash")
            } description: {
                Text("Connect an unlocked Android phone via USB to compare installed apps against F-Droid and tracked GitHub repositories.")
            } actions: {
                Button("Open USB Setup Guide") {
                    state.alerts.showingUSBOnboarding = true
                }
                .buttonStyle(.borderedProminent)
            }
        } else if case let .error(message, previous: nil) = inspectionState, reportState.value == nil {
            ContentUnavailableView {
                Label("Could Not Inspect Device", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") {
                    Task { await state.refreshAllSourcesAndDevice() }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if case let .error(message, previous: nil) = reportState {
            ContentUnavailableView {
                Label("Could Not Check Updates", systemImage: "exclamationmark.triangle")
            } description: {
                Text(message)
            } actions: {
                Button("Retry") {
                    Task { await state.refreshAllSourcesAndDevice() }
                }
                .buttonStyle(.borderedProminent)
            }
        } else if (inspectionState.isLoading || reportState.isLoading) && reportState.value == nil {
            AsyncLoadingView(
                title: "Checking for App Updates…",
                subtitle: "Comparing installed packages against F-Droid and tracked GitHub releases."
            )
        } else if inspectionState.isInitial && reportState.isInitial {
            ContentUnavailableView {
                Label("Ready to Check Updates", systemImage: "arrow.down.circle")
            } description: {
                Text("Inspect the connected device and compare installed apps against your configured sources.")
            } actions: {
                Button("Check Now") {
                    Task { await state.refreshAllSourcesAndDevice() }
                }
                .buttonStyle(.borderedProminent)
            }
        } else {
            let inlineError = reportState.errorMessage ?? inspectionState.errorMessage

            Group {
                if updates.report.eligibleUpdates.isEmpty
                    && updates.report.disabledAppUpdates.isEmpty
                    && updates.report.signatureMismatches.isEmpty
                    && updates.ignoredPackages.isEmpty
                    && (updates.batchProgress == nil || updates.batchProgress?.items.isEmpty == true) {
                    ContentUnavailableView {
                        Label("All Apps Are Up to Date", systemImage: "checkmark.circle")
                    } description: {
                        Text("\(updates.report.upToDateCount) managed app(s) up to date.")
                    } actions: {
                        Button("Refresh All Sources") {
                            Task { await state.refreshAllSourcesAndDevice() }
                        }
                        .disabled(state.isRefreshingAll)
                    }
                } else {
                    List(selection: $updates.selectedUpdateId) {
                        if let progress = updates.batchProgress, !progress.items.isEmpty {
                            Section("Batch Update Progress") {
                                ForEach(progress.items) { item in
                                    BatchUpdateRowView(
                                        item: item,
                                        iconURL: iconURL(for: item.update.source),
                                        iconLoader: state.iconLoader
                                    )
                                    .tag(item.update.id)
                                }
                            }
                        } else if !updates.report.eligibleUpdates.isEmpty {
                            Section("Available Updates (\(updates.report.eligibleUpdates.count))") {
                                ForEach(updates.report.eligibleUpdates) { update in
                                    AvailableUpdateRowView(
                                        update: update,
                                        iconURL: iconURL(for: update.source),
                                        iconLoader: state.iconLoader,
                                        updateBlockedReason: state.updateBlockedReason
                                    ) {
                                        Task { await state.runBatchUpdates([update]) }
                                    } onIgnore: {
                                        updates.ignoreUpdates(for: update.packageName)
                                    }
                                    .tag(update.id)
                                }
                            }
                        } else {
                            Section("Status") {
                                Label(
                                    "\(updates.report.upToDateCount) managed app(s) up to date",
                                    systemImage: "checkmark.circle.fill"
                                )
                                .foregroundStyle(.green)
                            }
                        }

                        if !updates.report.disabledAppUpdates.isEmpty {
                            Section("Disabled Apps with Updates — Excluded from Update All (\(updates.report.disabledAppUpdates.count))") {
                                ForEach(updates.report.disabledAppUpdates) { update in
                                    AvailableUpdateRowView(
                                        update: update,
                                        iconURL: iconURL(for: update.source),
                                        iconLoader: state.iconLoader,
                                        updateBlockedReason: state.updateBlockedReason
                                    ) {
                                        Task { await state.runBatchUpdates([update]) }
                                    } onIgnore: {
                                        updates.ignoreUpdates(for: update.packageName)
                                    }
                                    .tag(update.id)
                                }
                            }
                        }

                        if !updates.report.signatureMismatches.isEmpty {
                            Section("Signature Mismatches (Excluded from Update All)") {
                                ForEach(updates.report.signatureMismatches) { warning in
                                    SignatureMismatchRowView(warning: warning)
                                }
                            }
                        }

                        if !updates.ignoredPackages.isEmpty {
                            Section("Ignored Apps (\(updates.ignoredPackages.count))") {
                                ForEach(updates.ignoredPackages.sorted(), id: \.self) { pkg in
                                    IgnoredPackageRowView(
                                        packageName: pkg,
                                        displayName: state.displayName(forPackage: pkg),
                                        onResume: { updates.setIgnored(false, for: pkg) }
                                    )
                                }
                            }
                        }
                    }
                    .listStyle(.inset)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaBar(edge: .top, spacing: 0) {
                if let inlineError {
                    AsyncErrorBanner(message: inlineError) {
                        Task { await state.refreshAllSourcesAndDevice() }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                }
            }
        }
    }

    @ViewBuilder
    private var updateAllHeaderBar: some View {
        let progress = state.updates.batchProgress
        let isRunning = progress?.isRunning == true
        let eligibleCount = state.updates.report.eligibleUpdates.count

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if isRunning {
                    Button("Cancel", role: .destructive) {
                        state.updates.cancelBatchUpdate()
                    }
                    .disabled(progress?.isCancelling == true)
                } else {
                    Button("Update All (\(eligibleCount))") {
                        Task { await state.updateAllEligible() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!state.canUpdateAll)
                    .help(state.updateBlockedReason ?? "")

                    if let failed = progress?.failedUpdates, !failed.isEmpty {
                        Button("Retry Failed (\(failed.count))") {
                            Task { await state.retryFailedBatchUpdates() }
                        }
                        .disabled(!state.canUpdate)
                    }
                }

                Spacer()

                if let progress, progress.totalCount > 0 {
                    if progress.isRunning {
                        Text(progress.isCancelling ? "Cancelling after current install…" : "\(progress.completedCount) / \(progress.totalCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    } else {
                        HStack(spacing: 6) {
                            Text("Done: \(progress.succeededCount) updated")
                                .font(.caption)
                                .foregroundStyle(.green)
                            if progress.failedCount > 0 {
                                Text("• \(progress.failedCount) failed")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                            if progress.cancelledCount > 0 {
                                Text("• \(progress.cancelledCount) cancelled")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Button("Clear") {
                                state.updates.clearBatchProgress()
                            }
                            .buttonStyle(.borderless)
                            .font(.caption)
                        }
                    }
                }
            }

            if let progress, progress.isRunning {
                ProgressView(value: progress.overallFraction)
            }
        }
    }

    private func iconURL(for source: UpdateSource) -> URL? {
        if case let .fdroid(_, app, _) = source {
            return state.fdroid.iconURL(for: app)
        }
        return nil
    }
}

private struct UpdateSourceIconView: View {
    let source: UpdateSource
    let iconURL: URL?
    let iconLoader: ImageLoader
    var size: CGFloat = 34

    var body: some View {
        switch source {
        case .fdroid:
            RemoteIconView(url: iconURL, loader: iconLoader, fallbackSymbol: "app.dashed", size: size)
        case .gitRelease:
            SourceGlyphIcon(systemImage: "shippingbox.fill", tint: .purple, size: size)
        }
    }
}

private struct AvailableUpdateRowView: View {
    let update: AvailableUpdate
    let iconURL: URL?
    let iconLoader: ImageLoader
    let updateBlockedReason: String?
    let onUpdateSingle: () -> Void
    let onIgnore: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            UpdateSourceIconView(source: update.source, iconURL: iconURL, iconLoader: iconLoader, size: 34)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(update.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    StatusBadge.source(update.source.sourceLabel)
                    if update.isDisabled {
                        StatusBadge.disabled()
                    }
                }
                Text("\(update.installedVersionName) → \(update.availableVersionLabel)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Update", action: onUpdateSingle)
                .controlSize(.small)
                .disabled(updateBlockedReason != nil)
                .help(updateBlockedReason ?? "")
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Update Now", action: onUpdateSingle)
                .disabled(updateBlockedReason != nil)
            Divider()
            Button("Ignore Updates for This App", action: onIgnore)
        }
    }
}

private struct BatchUpdateRowView: View {
    let item: BatchUpdateItem
    let iconURL: URL?
    let iconLoader: ImageLoader

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            UpdateSourceIconView(source: item.update.source, iconURL: iconURL, iconLoader: iconLoader, size: 34)

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(item.update.displayName)
                        .font(.headline)
                    Spacer()
                    stateBadge
                }
                Text("\(item.update.installedVersionName) → \(item.update.availableVersionLabel) • \(item.update.source.sourceLabel)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)

                if case let .downloading(progress) = item.state, let fraction = progress.fractionCompleted {
                    ProgressView(value: fraction)
                } else if case let .failed(message) = item.state {
                    Text(message)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }
        }
        .padding(.vertical, 3)
    }

    @ViewBuilder
    private var stateBadge: some View {
        switch item.state {
        case .queued:
            Text("Queued").font(.caption2).foregroundStyle(.secondary)
        case let .downloading(p):
            if let f = p.fractionCompleted {
                Text("Downloading \(Int(f * 100))%").font(.caption2.monospacedDigit()).foregroundStyle(.blue)
            } else {
                Text("Downloading…").font(.caption2).foregroundStyle(.blue)
            }
        case .verifying:
            Text("Verifying…").font(.caption2).foregroundStyle(.blue)
        case .waitingToInstall:
            Text("Waiting for ADB…").font(.caption2).foregroundStyle(.secondary)
        case .installing:
            HStack(spacing: 4) {
                ProgressView().controlSize(.mini)
                Text("Installing…").font(.caption2).foregroundStyle(Color.accentColor)
            }
        case .done:
            Label("Done", systemImage: "checkmark.circle.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.green)
        case .failed:
            Label("Failed", systemImage: "xmark.circle.fill")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.red)
        case .cancelled:
            Text("Cancelled").font(.caption2).foregroundStyle(.secondary)
        }
    }
}

private struct SignatureMismatchRowView: View {
    let warning: SignatureMismatchWarning

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.shield.fill")
                    .foregroundStyle(.orange)
                Text(warning.displayName)
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Text(warning.sourceLabel)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Text("\(warning.packageName) • installed \(warning.installedVersionName), available \(warning.availableVersionLabel)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
            Text("Different signing key (manual uninstall & reinstall required to switch sources).")
                .font(.caption2)
                .foregroundStyle(.orange)
        }
        .padding(.vertical, 2)
    }
}

struct UpdateDetailView: View {
    @Bindable var state: AppState
    let update: AvailableUpdate

    private var iconURL: URL? {
        if case let .fdroid(_, app, _) = update.source {
            return state.fdroid.iconURL(for: app)
        }
        return nil
    }

    var body: some View {
        DetailPageContainer {
            DetailHeader {
                UpdateSourceIconView(source: update.source, iconURL: iconURL, iconLoader: state.iconLoader, size: 60)
            } info: {
                Text(update.displayName)
                    .font(.title.bold())
                HStack(spacing: 6) {
                    Text(update.packageName)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                    CopyButton(text: update.packageName, label: "package ID", iconOnly: true)
                }
                HStack(spacing: 8) {
                    Text("v\(update.installedVersionName) → \(update.availableVersionLabel)")
                        .font(.subheadline.monospaced())
                    StatusBadge.source(update.source.sourceLabel, tint: .accentColor, size: .regular)
                    if update.isDisabled {
                        StatusBadge.disabled("Disabled on device", size: .regular)
                    }
                }
            } actions: { alignment in
                AdaptiveButtonRow(alignment: alignment) {
                    switch update.source {
                    case let .fdroid(_, app, _):
                        Button("View in F-Droid") {
                            state.openInFDroidCatalog(app)
                        }
                    case let .gitRelease(appConfig, _, _):
                        if let trackedApp = state.gitRepos.apps.first(where: { $0.id == appConfig.id }) {
                            Button("View in GitHub Repos") {
                                state.openInGitRepos(trackedApp)
                            }
                        }
                    }

                    Button("Ignore Updates") {
                        state.updates.ignoreUpdates(for: update.packageName)
                    }
                    Button("Update Now") {
                        Task { await state.runBatchUpdates([update]) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(!state.canUpdate)
                    .help(state.updateBlockedReason ?? "")
                }
            }

            Divider()

            DetailSection("Release Notes") {
                if let notes = update.releaseNotes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    MarkdownNotesView(markdown: notes)
                } else {
                    Text("No release notes provided for this version.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
