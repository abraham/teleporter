import CryptoKit
import Foundation

public enum IconCacheError: Error, Equatable, Sendable {
    case httpError(url: String, statusCode: Int)
    case payloadTooLarge(actual: Int, max: Int)
    case emptyPayload
}

/// Asynchronous image-data loading seam so `ImageLoader` does not depend on a concrete cache actor.
public protocol ImageDataLoading: Sendable {
    func iconData(for url: URL) async throws -> Data
}

/// Two-tier (in-memory + disk) icon cache keyed by SHA-256 of the icon URL.
/// Coalesces concurrent requests for the same URL and automatically prunes disk growth.
public actor IconCache: ImageDataLoading {
    private let cacheDirectory: URL
    private let transport: any HTTPTransport
    private let maxIconBytes: Int
    private let maxMemoryEntries: Int
    private let maxDiskBytes: Int
    private var memoryCache: [String: Data] = [:]
    private var accessOrder: [String] = []
    private var inFlight: [String: Task<Data, Error>] = [:]
    private var writesSincePrune = 0

    public init(
        cacheDirectory: URL,
        transport: any HTTPTransport = URLSessionHTTPTransport(),
        maxIconBytes: Int = 2 * 1024 * 1024,
        maxMemoryEntries: Int = 256,
        maxDiskBytes: Int = 64 * 1024 * 1024
    ) {
        self.cacheDirectory = cacheDirectory
        self.transport = transport
        self.maxIconBytes = maxIconBytes
        self.maxMemoryEntries = maxMemoryEntries
        self.maxDiskBytes = maxDiskBytes
    }

    /// Returns cached icon bytes (memory -> disk) or downloads and caches them over HTTPS,
    /// coalescing concurrent downloads for the same URL.
    public func iconData(for url: URL) async throws -> Data {
        let key = Self.cacheKey(for: url)

        if let inMemory = memoryCache[key] {
            touchMemoryKey(key)
            return inMemory
        }

        let fileURL = cacheDirectory.appendingPathComponent(key)
        if let onDisk = try? Data(contentsOf: fileURL), !onDisk.isEmpty {
            storeInMemory(onDisk, for: key)
            try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: fileURL.path)
            return onDisk
        }

        if let existingTask = inFlight[key] {
            return try await existingTask.value
        }

        let transport = self.transport
        let maxBytes = self.maxIconBytes
        let fetchTask = Task<Data, Error> {
            let response = try await transport.get(url: url)
            guard response.statusCode == 200 else {
                throw IconCacheError.httpError(url: url.absoluteString, statusCode: response.statusCode)
            }
            guard !response.body.isEmpty else {
                throw IconCacheError.emptyPayload
            }
            guard response.body.count <= maxBytes else {
                throw IconCacheError.payloadTooLarge(actual: response.body.count, max: maxBytes)
            }
            return response.body
        }
        inFlight[key] = fetchTask

        let data: Data
        do {
            data = try await fetchTask.value
            inFlight.removeValue(forKey: key)
        } catch {
            inFlight.removeValue(forKey: key)
            throw error
        }

        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
        try data.write(to: fileURL, options: [.atomic])
        storeInMemory(data, for: key)

        writesSincePrune += 1
        if writesSincePrune >= 32 {
            writesSincePrune = 0
            try? prune(maxBytes: maxDiskBytes)
        }
        return data
    }

    /// Evicts oldest-accessed cached icon files until total disk usage is at or below `maxBytes`.
    public func prune(maxBytes: Int) throws {
        guard FileManager.default.fileExists(atPath: cacheDirectory.path) else { return }
        let urls = try FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        var entries: [(url: URL, size: Int, modified: Date)] = []
        var totalSize = 0
        for fileURL in urls {
            let values = try fileURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = values.fileSize ?? 0
            let modified = values.contentModificationDate ?? .distantPast
            entries.append((fileURL, size, modified))
            totalSize += size
        }

        guard totalSize > maxBytes else { return }
        entries.sort { $0.modified < $1.modified }

        for entry in entries where totalSize > maxBytes {
            try? FileManager.default.removeItem(at: entry.url)
            let key = entry.url.lastPathComponent
            memoryCache.removeValue(forKey: key)
            accessOrder.removeAll { $0 == key }
            totalSize -= entry.size
        }
    }

    public func clear() throws {
        memoryCache.removeAll()
        accessOrder.removeAll()
        if FileManager.default.fileExists(atPath: cacheDirectory.path) {
            try FileManager.default.removeItem(at: cacheDirectory)
        }
    }

    public static func cacheKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func storeInMemory(_ data: Data, for key: String) {
        memoryCache[key] = data
        touchMemoryKey(key)
        while accessOrder.count > maxMemoryEntries {
            let oldest = accessOrder.removeFirst()
            memoryCache.removeValue(forKey: oldest)
        }
    }

    private func touchMemoryKey(_ key: String) {
        accessOrder.removeAll { $0 == key }
        accessOrder.append(key)
    }
}
