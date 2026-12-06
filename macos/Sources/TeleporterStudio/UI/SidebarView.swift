import SwiftUI
import TeleporterCore
import TeleporterPresentation

struct SidebarView: View {
    @Bindable var state: AppState

    var body: some View {
        List(SidebarSection.allCases, selection: $state.selectedSection) { section in
            Label(section.rawValue, systemImage: section.systemImage)
                .badge(badgeCount(for: section))
                .tag(section)
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                Divider()
                SettingsLink {
                    HStack(spacing: 8) {
                        Label("Settings…", systemImage: "gearshape")
                            .font(.subheadline)
                        Spacer()
                        Text("⌘,")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Open Teleporter Studio Settings (⌘,)")
            }
        }
        .navigationTitle("Teleporter Studio")
    }

    private func badgeCount(for section: SidebarSection) -> Int {
        switch section {
        case .updates: return state.updates.report.eligibleUpdates.count
        case .gitRepos: return state.gitRepos.apps.count
        case .installed: return state.device.installedPackages.count
        case .fdroidCatalog, .sourcesSettings: return 0
        }
    }
}
