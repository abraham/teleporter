import SwiftUI
import TeleporterCore
import TeleporterPresentation

/// The App menu: what the detail page and context menus offer for the selected app or repository.
struct AppCommands: Commands {
    let state: AppState
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandMenu("App") {
            Button((state.selectedInstallAction ?? .install).title()) {
                perform { Task { await state.installSelected() } }
            }
            .disabled(state.selectedInstallAction == nil)

            Button(state.isSelectedIgnored ? "Resume Updates" : "Ignore Updates") {
                state.toggleIgnoreSelected()
            }
            .disabled(state.selectedInstalledPackage == nil)

            Button("Uninstall…") {
                perform { state.requestUninstallSelected() }
            }
            .disabled(!state.canUninstallSelected)

            Divider()

            Button("Update All") {
                perform {
                    state.selectedSection = .updates
                    Task { await state.updateAllEligible() }
                }
            }
            .keyboardShortcut("u", modifiers: [.command, .option])
            .disabled(!state.canUpdateAll)

            Divider()

            Button("Remove Repository…") {
                perform { state.requestRemoveSelectedSource() }
            }
            .disabled(state.selectedRemovableSource == nil)
        }
    }

    /// Progress and confirmations appear in the main window, which may be closed or behind Settings.
    private func perform(_ action: () -> Void) {
        openWindow(id: "main")
        action()
    }
}
