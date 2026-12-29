import Foundation
import TeleporterCore

/// What is selected in the Sources section.
public enum SourceSelection: Hashable, Sendable {
    case fdroidRepo(String)
    case ignoredApps
}

/// What is selected in the current section, for the actions in the menu bar and the Delete key.
extension AppState {
    private enum SelectedApp {
        case fdroid(StoredFDroidApp)
        case git(StoredGitReleaseApp)
        case update(AvailableUpdate)
        case installed(InstalledPackageInfo)

        var packageName: String? {
            switch self {
            case let .fdroid(app): app.packageName
            case let .git(app): app.config.pinnedPackageName
            case let .update(update): update.packageName
            case let .installed(package): package.packageName
            }
        }
    }

    private var selectedApp: SelectedApp? {
        switch selectedSection {
        case .fdroidCatalog: fdroid.selectedApp.map(SelectedApp.fdroid)
        case .gitRepos: gitRepos.selectedApp.map(SelectedApp.git)
        case .updates: updates.selectedUpdate.map(SelectedApp.update)
        case .installed: device.selectedInstalledPackage.map(SelectedApp.installed)
        case .sourcesSettings: nil
        }
    }

    // MARK: - Installing

    /// What the install button does for `app`, which must be the one selected in the catalog.
    public func installAction(for app: StoredFDroidApp) -> InstallAction {
        let installed = device.installedPackages[app.packageName]
        guard let version = fdroid.selectedVersion else { return installed == nil ? .install : .reinstall }
        return InstallAction(version: version, installed: installed)
    }

    public func installAction(for app: StoredGitReleaseApp) -> InstallAction {
        let installed = app.config.pinnedPackageName.flatMap { device.installedPackages[$0] }
        guard let release = gitRepos.displayedRelease(for: app) else { return installed == nil ? .install : .reinstall }
        return InstallAction(release: release, app: app.config, installed: installed)
    }

    /// What `installSelected()` would do, or nil when it can't do anything right now.
    public var selectedInstallAction: InstallAction? {
        guard device.activeSession != nil, let selectedApp else { return nil }
        switch selectedApp {
        case let .fdroid(app):
            guard fdroid.selectedVersion != nil, device.activeInstallStages[app.id] == nil else { return nil }
            return installAction(for: app)
        case let .git(app):
            guard gitRepos.displayedRelease(for: app) != nil, gitRepos.selectedAsset(for: app.id) != nil,
                  device.activeInstallStages[app.id] == nil else { return nil }
            return installAction(for: app)
        case .update:
            return canUpdate ? .update : nil
        case let .installed(package):
            return canUpdate && availableUpdate(for: package) != nil ? .update : nil
        }
    }

    public func installSelected() async {
        guard selectedInstallAction != nil, let selectedApp else { return }
        switch selectedApp {
        case let .fdroid(app):
            guard let version = fdroid.selectedVersion else { return }
            await installFDroidApp(app: app, version: version)
        case let .git(app):
            guard let release = gitRepos.displayedRelease(for: app),
                  let asset = gitRepos.selectedAsset(for: app.id) else { return }
            await installGitReleaseApp(app: app, release: release, asset: asset)
        case let .update(update):
            await runBatchUpdates([update])
        case let .installed(package):
            guard let update = availableUpdate(for: package) else { return }
            await runBatchUpdates([update])
        }
    }

    private func availableUpdate(for package: InstalledPackageInfo) -> AvailableUpdate? {
        let report = updates.report
        return (report.eligibleUpdates + report.disabledAppUpdates).first { $0.packageName == package.packageName }
    }

    // MARK: - Managing

    /// The selected app's copy on the phone, or nil when it isn't installed.
    public var selectedInstalledPackage: InstalledPackageInfo? {
        selectedApp?.packageName.flatMap { device.installedPackages[$0] }
    }

    public var canUninstallSelected: Bool {
        guard selectedInstalledPackage != nil else { return false }
        switch selectedApp {
        case let .fdroid(app): return device.activeInstallStages[app.id] == nil
        case let .git(app): return device.activeInstallStages[app.id] == nil
        case .update, .installed: return true
        case nil: return false
        }
    }

    /// Asks for confirmation before uninstalling the selected app.
    public func requestUninstallSelected() {
        guard canUninstallSelected, let package = selectedInstalledPackage else { return }
        requestUninstall(package.packageName)
    }

    public var isSelectedIgnored: Bool {
        selectedInstalledPackage.map { updates.ignoredPackages.contains($0.packageName) } ?? false
    }

    public func toggleIgnoreSelected() {
        guard let package = selectedInstalledPackage else { return }
        updates.setIgnored(!isSelectedIgnored, for: package.packageName)
    }

    // MARK: - Removing Sources

    /// The selected repository, if it can be removed.
    public var selectedRemovableSource: PendingSourceRemoval? {
        switch selectedSection {
        case .gitRepos:
            return gitRepos.selectedApp.map { .gitRepo(id: $0.id, name: $0.config.displayName) }
        case .sourcesSettings:
            guard case let .fdroidRepo(id) = selectedSource, id != Self.officialFDroidRepo.id,
                  let repo = fdroid.repos.first(where: { $0.id == id }) else { return nil }
            return .fdroidRepo(id: id, name: repo.config.name)
        case .updates, .fdroidCatalog, .installed:
            return nil
        }
    }

    /// Asks for confirmation before removing the selected repository.
    public func requestRemoveSelectedSource() {
        guard let source = selectedRemovableSource else { return }
        alerts.pendingSourceRemoval = source
    }

    /// Removes a repository once the user has confirmed it (`InstallAlertsStore.pendingSourceRemoval`).
    @discardableResult
    public func removeSource(_ source: PendingSourceRemoval) -> Task<Void, Never> {
        switch source {
        case let .fdroidRepo(id, _):
            if selectedSource == .fdroidRepo(id) {
                selectedSource = .fdroidRepo(Self.officialFDroidRepo.id)
            }
            return fdroid.deleteRepo(id: id)
        case let .gitRepo(id, _):
            return gitRepos.deleteRepo(id: id)
        }
    }
}
