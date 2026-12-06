import CryptoKit
import Foundation

/// Backwards-compatible alias for `APKCacheManager`.
public typealias APKDownloadManager = APKCacheManager

private struct CachedETagEntry: Codable {
    let url: String
    let etag: String
    let sha256: String
}

/// Manages content-addressed APK caching, ETag (`304`) and `Range`/`If-Range` (`206`) resume sidecars,
/// SHA-256 checksum verification, per-URL download coalescing, and LRU disk pruning.
public actor APKCacheManager {
    private let cacheDirectory: URL
    private let downloader: any APKStreamingDownloader
    private let allowInsecureLoopback: Bool
    private var activeURLKeys: Set<String> = []
    private var urlWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    public init(
        cacheDirectory: URL,
        downloader: (any APKStreamingDownloader)? = nil,
        allowInsecureLoopback: Bool = false
    ) {
        self.cacheDirectory = cacheDirectory
        self.allowInsecureLoopback = allowInsecureLoopback
        self.downloader = downloader ?? URLSessionAPKDownloader(allowInsecureLoopback: allowInsecureLoopback)
    }

    private func acquireURLSlot(_ key: String) async {
        if !activeURLKeys.contains(key) {
            activeURLKeys.insert(key)
            return
        }
        await withCheckedContinuation { continuation in
            urlWaiters[key, default: []].append(continuation)
        }
    }

    private func releaseURLSlot(_ key: String) {
        if var queue = urlWaiters[key], !queue.isEmpty {
            let next = queue.removeFirst()
            if queue.isEmpty {
                urlWaiters.removeValue(forKey: key)
            } else {
                urlWaiters[key] = queue
            }
            next.resume()
        } else {
            activeURLKeys.remove(key)
        }
    }

    /// Downloads (or resumes / reuses a verified cached copy of) an APK and verifies `expectedSha256` if provided.
    public func downloadAPK(
        from url: URL,
        expectedSha256: String? = nil,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void = { _ in }
    ) async throws -> URL {
        guard TeleporterURLSession.isAllowedURL(url, allowInsecureLoopback: allowInsecureLoopback) else {
            throw APKDownloadError.insecureURL(url.absoluteString)
        }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let urlKey = Self.urlCacheKey(for: url)
        await acquireURLSlot(urlKey)
        defer { releaseURLSlot(urlKey) }

        let normalizedExpected = expectedSha256?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // 1. Exact SHA-256 cache hit fast path (no network hit).
        if let expected = normalizedExpected, !expected.isEmpty {
            let cachedURL = cacheDirectory.appendingPathComponent("\(expected).apk")
            if FileManager.default.fileExists(atPath: cachedURL.path),
               let existingSha = try? Self.sha256File(at: cachedURL),
               existingSha == expected {
                let size = (try? FileManager.default.attributesOfItem(atPath: cachedURL.path)[.size] as? Int64) ?? 0
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cachedURL.path)
                onProgress(APKDownloadProgress(bytesWritten: size, totalBytes: size))
                return cachedURL
            }
        }

        let partURL = cacheDirectory.appendingPathComponent("part-\(urlKey).apk.part")
        let resumeMetaURL = cacheDirectory.appendingPathComponent("part-\(urlKey).resume.json")
        let etagSidecarURL = cacheDirectory.appendingPathComponent("etag-\(urlKey).json")

        // 2. Check for an existing partial download that can be resumed via HTTP Range/If-Range.
        let existingPartBytes: Int64 = {
            guard FileManager.default.fileExists(atPath: partURL.path),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: partURL.path),
                  let size = attrs[.size] as? Int64,
                  size > 0 else {
                return 0
            }
            return size
        }()
        let savedResumeMeta: APKDownloadMetadata? = existingPartBytes > 0
            ? Self.readResumeMetadata(at: resumeMetaURL)
            : nil

        // 3. When no expected SHA-256 is known and we aren't resuming a partial file, check ETag sidecar for 304 reuse.
        var cachedETagEntry: CachedETagEntry?
        if (normalizedExpected == nil || normalizedExpected?.isEmpty == true),
           existingPartBytes == 0,
           let entry = Self.readETagEntry(at: etagSidecarURL) {
            let candidateURL = cacheDirectory.appendingPathComponent("\(entry.sha256).apk")
            if FileManager.default.fileExists(atPath: candidateURL.path),
               let existingSha = try? Self.sha256File(at: candidateURL),
               existingSha == entry.sha256 {
                cachedETagEntry = entry
            }
        }

        let outcome: APKDownloadOutcome
        do {
            outcome = try await downloader.downloadResumable(
                from: url,
                to: partURL,
                existingBytes: existingPartBytes,
                resumeMetadata: savedResumeMeta,
                ifNoneMatch: cachedETagEntry?.etag,
                allowUnvalidatedRange: (normalizedExpected?.isEmpty == false),
                onMetadata: { meta in
                    Self.writeResumeMetadata(meta, to: resumeMetaURL)
                },
                onProgress: onProgress
            )
        } catch {
            if !FileManager.default.fileExists(atPath: partURL.path) {
                try? FileManager.default.removeItem(at: resumeMetaURL)
            }
            throw error
        }

        switch outcome {
        case .notModified:
            try? FileManager.default.removeItem(at: partURL)
            try? FileManager.default.removeItem(at: resumeMetaURL)
            if let entry = cachedETagEntry {
                let cachedURL = cacheDirectory.appendingPathComponent("\(entry.sha256).apk")
                let size = (try? FileManager.default.attributesOfItem(atPath: cachedURL.path)[.size] as? Int64) ?? 0
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: cachedURL.path)
                onProgress(APKDownloadProgress(bytesWritten: size, totalBytes: size))
                return cachedURL
            }
            throw APKDownloadError.emptyDownload

        case let .downloaded(actualSha, meta, _):
            try? FileManager.default.removeItem(at: resumeMetaURL)

            if let expected = normalizedExpected, !expected.isEmpty, actualSha != expected {
                try? FileManager.default.removeItem(at: partURL)
                throw APKDownloadError.checksumMismatch(expected: expected, actual: actualSha)
            }

            let finalURL = cacheDirectory.appendingPathComponent("\(actualSha).apk")
            if FileManager.default.fileExists(atPath: finalURL.path),
               let existingSha = try? Self.sha256File(at: finalURL),
               existingSha == actualSha {
                try? FileManager.default.removeItem(at: partURL)
            } else {
                if FileManager.default.fileExists(atPath: finalURL.path) {
                    try? FileManager.default.removeItem(at: finalURL)
                }
                do {
                    try FileManager.default.moveItem(at: partURL, to: finalURL)
                } catch {
                    try? FileManager.default.removeItem(at: partURL)
                    throw APKDownloadError.fileSystemError(error.localizedDescription)
                }
            }

            if let etag = meta.etag?.trimmingCharacters(in: .whitespacesAndNewlines), !etag.isEmpty {
                Self.writeETagEntry(
                    CachedETagEntry(url: url.absoluteString, etag: etag, sha256: actualSha),
                    to: etagSidecarURL
                )
            }
            return finalURL
        }
    }

    public func pruneCache(maxBytes: Int64) throws {
        guard FileManager.default.fileExists(atPath: cacheDirectory.path) else { return }
        let urls = try FileManager.default.contentsOfDirectory(
            at: cacheDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        )

        var entries: [(url: URL, size: Int64, modified: Date)] = []
        var totalSize: Int64 = 0
        for url in urls {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            entries.append((url, size, modified))
            totalSize += size
        }

        guard totalSize > maxBytes else { return }
        entries.sort { $0.modified < $1.modified }

        for entry in entries where totalSize > maxBytes {
            try? FileManager.default.removeItem(at: entry.url)
            totalSize -= entry.size
        }

        // Clean up orphaned metadata sidecars referencing removed APKs or .part files.
        let remaining = try FileManager.default.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil)
        let remainingNames = Set(remaining.map(\.lastPathComponent))
        for fileURL in remaining {
            let name = fileURL.lastPathComponent
            if name.hasSuffix(".resume.json") {
                let expectedPart = name.replacingOccurrences(of: ".resume.json", with: ".apk.part")
                if !remainingNames.contains(expectedPart) {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            } else if name.hasPrefix("etag-"), name.hasSuffix(".json") {
                if let entry = Self.readETagEntry(at: fileURL),
                   !remainingNames.contains("\(entry.sha256).apk") {
                    try? FileManager.default.removeItem(at: fileURL)
                }
            }
        }
    }

    public static func sha256File(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 65_536), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func urlCacheKey(for url: URL) -> String {
        SHA256.hash(data: Data(url.absoluteString.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
            .prefix(24)
            .description
    }

    private static func readResumeMetadata(at url: URL) -> APKDownloadMetadata? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(APKDownloadMetadata.self, from: data)
    }

    private static func writeResumeMetadata(_ metadata: APKDownloadMetadata, to url: URL) {
        guard let data = try? JSONEncoder().encode(metadata) else { return }
        try? data.write(to: url, options: [.atomic])
    }

    private static func readETagEntry(at url: URL) -> CachedETagEntry? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedETagEntry.self, from: data)
    }

    private static func writeETagEntry(_ entry: CachedETagEntry, to url: URL) {
        guard let data = try? JSONEncoder().encode(entry) else { return }
        try? data.write(to: url, options: [.atomic])
    }
}
