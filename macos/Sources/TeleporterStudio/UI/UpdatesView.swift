import SwiftUI
import TeleporterCore

struct UpdatesListView: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(spacing: 0) {
            updateAllHeaderBar
                .padding(.horizontal, 12)
                .padding(.vertical, 10)

            Divider()

            if state.selectedDevice?.state.isReady != true {
                ContentUnavailableView {
                    Label("Connect Device to Check Updates", systemImage: "iphone.slash")
                } description: {
                    Text("Connect an unlocked Android phone via USB to compare installed apps against F-Droid and tracked GitHub repositories.")
                } actions: {
                    Button("Open USB Setup Guide") {
                        state.showingUSBOnboarding = true
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else if state.updateReport.eligibleUpdates.isEmpty
                        && state.updateReport.disabledAppUpdates.isEmpty
                        && state.updateReport.signatureMismatches.isEmpty
                        && state.ignoredPackages.isEmpty
                        && (state.batchProgress == nil || state.batchProgress?.items.isEmpty == true) {
                ContentUnavailableView {
                    Label("All Apps Are Up to Date", systemImage: "checkmark.circle")
                } description: {
                    Text("\(state.updateReport.upToDateCount) managed app(s) up to date.")
                } actions: {
                    Button("Refresh All Sources") {
                        Task { await state.refreshAllSourcesAndDevice() }
                    }
                    .disabled(state.isSyncingFDroid || state.isRefreshingGitRepos || state.isLoadingDevice)
                }
            } else {
                List(selection: $state.selectedUpdateId) {
                    if let progress = state.batchProgress, !progress.items.isEmpty {
                        Section("Batch Update Progress") {
                            ForEach(progress.items) { item in
                                BatchUpdateRowView(item: item)
                                    .tag(item.update.id)
                            }
                        }
                    } else if !state.updateReport.eligibleUpdates.isEmpty {
                        Section("Available Updates (\(state.updateReport.eligibleUpdates.count))") {
                            ForEach(state.updateReport.eligibleUpdates) { update in
                                AvailableUpdateRowView(update: update) {
                                    Task { await state.runBatchUpdates([update]) }
                                } onIgnore: {
                                    state.ignoreUpdates(for: update.packageName)
                                }
                                .tag(update.id)
                            }
                        }
                    } else {
                        Section("Status") {
                            Label(
                                "\(state.updateReport.upToDateCount) managed app(s) up to date",
                                systemImage: "checkmark.circle.fill"
                            )
                            .foregroundStyle(.green)
                        }
                    }

                    if !state.updateReport.disabledAppUpdates.isEmpty {
                        Section("Disabled Apps with Updates — Excluded from Update All (\(state.updateReport.disabledAppUpdates.count))") {
                            ForEach(state.updateReport.disabledAppUpdates) { update in
                                AvailableUpdateRowView(update: update) {
                                    Task { await state.runBatchUpdates([update]) }
                                } onIgnore: {
                                    state.ignoreUpdates(for: update.packageName)
                                }
                                .tag(update.id)
                            }
                        }
                    }

                    if !state.updateReport.signatureMismatches.isEmpty {
                        Section("Signature Mismatches (Excluded from Update All)") {
                            ForEach(state.updateReport.signatureMismatches) { warning in
                                SignatureMismatchRowView(warning: warning)
                            }
                        }
                    }

                    if !state.ignoredPackages.isEmpty {
                        Section("Ignored Apps (\(state.ignoredPackages.count))") {
                            ForEach(state.ignoredPackages.sorted(), id: \.self) { pkg in
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(state.displayName(forPackage: pkg))
                                            .font(.subheadline.weight(.medium))
                                        if state.displayName(forPackage: pkg) != pkg {
                                            Text(pkg)
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Button("Resume Updates") {
                                        state.setIgnored(false, for: pkg)
                                    }
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                }
                .listStyle(.inset)
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    Task { await state.refreshAllSourcesAndDevice() }
                } label: {
                    if state.isSyncingFDroid || state.isRefreshingGitRepos || state.isLoadingDevice {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Refresh All", systemImage: "arrow.clockwise")
                    }
                }
                .disabled(state.isSyncingFDroid || state.isRefreshingGitRepos || state.isLoadingDevice)
                .help("Sync F-Droid, check GitHub releases, and refresh installed apps")
            }
        }
    }

    @ViewBuilder
    private var updateAllHeaderBar: some View {
        let progress = state.batchProgress
        let isRunning = progress?.isRunning == true
        let eligibleCount = state.updateReport.eligibleUpdates.count

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if isRunning {
                    Button("Cancel", role: .destructive) {
                        state.cancelBatchUpdate()
                    }
                    .disabled(progress?.isCancelling == true)
                } else {
                    Button("Update All (\(eligibleCount))") {
                        Task { await state.updateAllEligible() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.selectedDevice?.state.isReady != true || eligibleCount == 0)

                    if let failed = progress?.failedUpdates, !failed.isEmpty {
                        Button("Retry Failed (\(failed.count))") {
                            Task { await state.retryFailedBatchUpdates() }
                        }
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
                                state.batchProgress = nil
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
}

private struct AvailableUpdateRowView: View {
    let update: AvailableUpdate
    let onUpdateSingle: () -> Void
    let onIgnore: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(update.displayName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(update.source.sourceLabel)
                        .font(.caption2)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.15), in: Capsule())
                    if update.isDisabled {
                        Text("Disabled")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.18), in: Capsule())
                    }
                }
                Text("\(update.installedVersionName) → \(update.availableVersionLabel)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button("Update", action: onUpdateSingle)
                .controlSize(.small)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Update Now", action: onUpdateSingle)
            Divider()
            Button("Ignore Updates for This App", action: onIgnore)
        }
    }
}

private struct BatchUpdateRowView: View {
    let item: BatchUpdateItem

    var body: some View {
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(update.displayName)
                            .font(.title.bold())
                        Text(update.packageName)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                        HStack(spacing: 8) {
                            Text("v\(update.installedVersionName) → \(update.availableVersionLabel)")
                                .font(.subheadline.monospaced())
                            Text(update.source.sourceLabel)
                                .font(.caption)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                            if update.isDisabled {
                                Text("Disabled on device")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.secondary.opacity(0.16), in: Capsule())
                            }
                        }
                    }

                    Spacer()

                    HStack(spacing: 8) {
                        Button("Ignore Updates") {
                            state.ignoreUpdates(for: update.packageName)
                        }
                        Button("Update Now") {
                            Task { await state.runBatchUpdates([update]) }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(state.batchProgress?.isRunning == true || state.selectedDevice?.state.isReady != true)
                    }
                }

                Divider()

                GroupBox("Release Notes") {
                    if let notes = update.releaseNotes, !notes.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        MarkdownNotesView(markdown: notes)
                            .padding(6)
                    } else {
                        Text("No release notes provided for this version.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(20)
        }
    }
}
