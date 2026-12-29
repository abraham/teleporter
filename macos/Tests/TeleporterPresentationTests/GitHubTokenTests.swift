import Foundation
import os
import Testing
import TeleporterCore
import TeleporterPresentation

/// Holds every save until released, like a Keychain call waiting for the user to answer a prompt.
private final class PromptingTokenStore: TokenStore {
    private struct State {
        var tokens: [String: String] = [:]
        var waiting: [CheckedContinuation<Bool, Never>] = []
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var waitingCount: Int { state.withLock { $0.waiting.count } }

    func answerPrompt(allow: Bool) {
        let waiting = state.withLock { s in
            defer { s.waiting = [] }
            return s.waiting
        }
        waiting.forEach { $0.resume(returning: allow) }
    }

    func readToken(for account: String) async throws -> String? {
        state.withLock { $0.tokens[account] }
    }

    func saveToken(_ token: String, for account: String) async throws {
        let allowed = await withCheckedContinuation { continuation in
            state.withLock { $0.waiting.append(continuation) }
        }
        guard allowed else { throw TokenStoreError.keychainFailure(-128) }
        state.withLock { $0.tokens[account] = token }
    }

    func deleteToken(for account: String) async throws {
        state.withLock { $0.tokens[account] = nil }
    }
}

@MainActor
@Suite("GitHub token")
struct GitHubTokenTests {
    @Test("Saving waits for a Keychain prompt without blocking the UI, is flushed on quit, and keeps the old token when denied")
    func savingWithKeychainPrompt() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("teleporter-token-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = PromptingTokenStore()
        let container = try PresentationTestFixtures.makeContainer(tempDir: tempDir, tokenStore: store)
        let state = AppState(container: container, autoLoad: false)
        await state.finishPendingWrites()

        let save = Task { await state.saveGitHubToken("ghp_first") }
        await PresentationTestFixtures.waitUntil { store.waitingCount == 1 }
        #expect(state.gitHubTokenState.isLoading)
        #expect(!state.hasGitHubToken)
        #expect(state.hasPendingWrites)
        #expect(await !state.saveGitHubToken("ghp_ignored"))

        let quit = Task { await state.finishPendingWrites() }
        store.answerPrompt(allow: true)
        await quit.value
        #expect(!state.hasPendingWrites)
        #expect(await save.value)
        #expect(state.gitHubTokenState == .success(true))
        #expect(try await store.readToken(for: GitHubReleaseProvider.tokenAccount) == "ghp_first")

        let denied = Task { await state.saveGitHubToken("ghp_second") }
        await PresentationTestFixtures.waitUntil { store.waitingCount == 1 }
        store.answerPrompt(allow: false)
        #expect(await !denied.value)
        #expect(state.gitHubTokenState.isError)
        #expect(state.hasGitHubToken)
        #expect(state.alerts.errorMessage?.contains("Keychain error") == true)
        state.shutdown()
    }
}
