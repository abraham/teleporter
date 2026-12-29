import Foundation

/// What installing a chosen version does to the copy already on the phone.
public enum InstallAction: Equatable, Sendable {
    case install
    case update
    case reinstall
    /// Android refuses this unless the newer copy is uninstalled first.
    case installOlder

    public init(version: FDroidPackageVersion, installed: InstalledPackageInfo?) {
        guard let installed else {
            self = .install
            return
        }
        if version.versionCode > installed.versionCode {
            self = .update
        } else if version.versionCode == installed.versionCode {
            self = .reinstall
        } else {
            self = .installOlder
        }
    }

    /// Releases don't state their APK's version code, so this goes by the last recorded install and the version in
    /// the tag. A release that can't be compared counts as an update.
    public init(release: GitRelease, app: GitReleaseAppConfig, installed: InstalledPackageInfo?) {
        guard let installed else {
            self = .install
            return
        }

        let lastInstallApplies = app.lastInstallApplies(to: installed)
        let lastTag = lastInstallApplies ? app.lastInstalledTag : nil

        if lastInstallApplies, app.lastInstalledReleaseId == release.id {
            self = .reinstall
            return
        }
        if let lastTag, VersionComparator.normalizeTag(lastTag) == VersionComparator.normalizeTag(release.tagName) {
            self = .reinstall
            return
        }

        if let candidate = VersionComparator.parse(release.tagName) {
            for known in [installed.versionName, lastTag].compactMap({ $0.flatMap(VersionComparator.parse) }) {
                if candidate < known {
                    self = .installOlder
                    return
                }
                if !(known < candidate) {
                    self = .reinstall
                    return
                }
            }
        }
        self = .update
    }
}
