import Foundation

/// Runs user-initiated `CatalogStore` writes off the main actor in the order they were made.
/// Shared by all feature stores through `AppContainer.mutations`.
@MainActor
public final class StoreMutationQueue {
    private var tail: Task<Void, Never>?
    private var unfinishedCount = 0

    /// Increments whenever a write settles. A reload that observes a change while reading must read again,
    /// because its snapshot may predate that write.
    private(set) var revision = 0

    public nonisolated init() {}

    public var isIdle: Bool {
        unfinishedCount == 0
    }

    func enqueue<T: Sendable>(_ write: @escaping @Sendable () async throws -> T) -> Task<T, any Error> {
        let previous = tail
        unfinishedCount += 1
        let task = Task {
            defer {
                unfinishedCount -= 1
                revision += 1
            }
            await previous?.value
            return try await write()
        }
        tail = Task { _ = await task.result }
        return task
    }

    public func waitUntilIdle() async {
        while !isIdle {
            await tail?.value
        }
    }
}

/// Edits shown in the UI before their write settles, keyed by record ID.
struct PendingEdits<Edit> {
    private var edits: [String: (token: Int, edit: Edit)] = [:]
    private var lastToken = 0

    subscript(id: String) -> Edit? {
        edits[id]?.edit
    }

    var all: [String: Edit] {
        edits.mapValues(\.edit)
    }

    mutating func begin(_ edit: Edit, for id: String) -> Int {
        lastToken += 1
        edits[id] = (lastToken, edit)
        return lastToken
    }

    /// Clears the edit unless a newer one for the same record has replaced it.
    mutating func finish(_ token: Int, for id: String) {
        if edits[id]?.token == token {
            edits[id] = nil
        }
    }
}
