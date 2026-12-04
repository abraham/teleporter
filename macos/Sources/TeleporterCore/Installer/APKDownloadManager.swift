import CryptoKit
import Foundation

public struct APKDownloadProgress: Equatable, Sendable {
    public let bytesWritten: Int64
    public let totalBytes: Int64?

    public var fractionCompleted: Double? {
        guard let totalBytes, totalBytes > 0 else { return nil }
        return min(1.0, max(0.0, Double(bytesWritten) / Double(totalBytes)))
    }

    public init(bytesWritten: Int64, totalBytes: Int64?) {
        self.bytesWritten = bytesWritten
        self.totalBytes = totalBytes
    }
}

public enum APKDownloadError: Error, Equatable, Sendable {
    case insecureURL(String)
    case httpError(url: String, statusCode: Int)
    case checksumMismatch(expected: String, actual: String)
    case emptyDownload
    case fileSystemError(String)
}

public protocol APKStreamingDownloader: Sendable {
    /// Downloads `url` to `destinationURL`, invoking `onProgress` as chunks arrive,
    /// and returns the computed lowercase SHA-256 hex digest of the downloaded file.
    func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String
}

/// Streaming `URLSession` APK downloader that computes SHA-256 incrementally while writing to disk.
public struct URLSessionAPKDownloader: APKStreamingDownloader {
    private let session: URLSession

    public init(session: URLSession = TeleporterURLSession.downloadSession) {
        self.session = session
    }

    public func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String {
        guard TeleporterURLSession.isAllowedURL(url) else {
            throw APKDownloadError.insecureURL(url.absoluteString)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let (asyncBytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw APKDownloadError.httpError(url: url.absoluteString, statusCode: -1)
        }
        guard (200...299).contains(http.statusCode) else {
            throw APKDownloadError.httpError(url: url.absoluteString, statusCode: http.statusCode)
        }

        let expectedLength: Int64? = http.expectedContentLength > 0 ? http.expectedContentLength : nil

        let parent = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)

        let handle: FileHandle
        do {
            handle = try FileHandle(forWritingTo: destinationURL)
        } catch {
            throw APKDownloadError.fileSystemError(error.localizedDescription)
        }
        defer { try? handle.close() }

        var hasher = SHA256()
        var buffer = Data()
        buffer.reserveCapacity(65_536)
        var totalWritten: Int64 = 0
        var lastReported: Int64 = 0

        for try await byte in asyncBytes {
            buffer.append(byte)
            if buffer.count >= 65_536 {
                try handle.write(contentsOf: buffer)
                hasher.update(data: buffer)
                totalWritten += Int64(buffer.count)
                buffer.removeAll(keepingCapacity: true)
                if totalWritten - lastReported >= 65_536 {
                    lastReported = totalWritten
                    onProgress(APKDownloadProgress(bytesWritten: totalWritten, totalBytes: expectedLength))
                }
            }
        }

        if !buffer.isEmpty {
            try handle.write(contentsOf: buffer)
            hasher.update(data: buffer)
            totalWritten += Int64(buffer.count)
        }

        guard totalWritten > 0 else {
            try? FileManager.default.removeItem(at: destinationURL)
            throw APKDownloadError.emptyDownload
        }

        onProgress(APKDownloadProgress(bytesWritten: totalWritten, totalBytes: expectedLength ?? totalWritten))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

/// Manages APK downloads, SHA-256 checksum verification, cache reuse, and LRU disk pruning.
public actor APKDownloadManager {
    private let cacheDirectory: URL
    private let downloader: any APKStreamingDownloader

    public init(
        cacheDirectory: URL,
        downloader: any APKStreamingDownloader = URLSessionAPKDownloader()
    ) {
        self.cacheDirectory = cacheDirectory
        self.downloader = downloader
    }

    /// Downloads (or reuses a verified cached copy of) an APK and verifies `expectedSha256` if provided.
    public func downloadAPK(
        from url: URL,
        expectedSha256: String? = nil,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void = { _ in }
    ) async throws -> URL {
        guard TeleporterURLSession.isAllowedURL(url) else {
            throw APKDownloadError.insecureURL(url.absoluteString)
        }
        try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)

        let normalizedExpected = expectedSha256?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()

        // Cache hit fast path when expected SHA-256 is known and cached file passes hash verification.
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

        let partURL = cacheDirectory.appendingPathComponent("download-\(UUID().uuidString).apk.part")
        defer { try? FileManager.default.removeItem(at: partURL) }

        let actualSha = try await downloader.download(from: url, to: partURL, onProgress: onProgress)

        if let expected = normalizedExpected, !expected.isEmpty, actualSha != expected {
            throw APKDownloadError.checksumMismatch(expected: expected, actual: actualSha)
        }

        let finalURL = cacheDirectory.appendingPathComponent("\(actualSha).apk")
        // If another task already cached the exact same verified SHA-256 file, reuse it without unlinking underneath readers.
        if FileManager.default.fileExists(atPath: finalURL.path),
           let existingSha = try? Self.sha256File(at: finalURL),
           existingSha == actualSha {
            return finalURL
        }
        if FileManager.default.fileExists(atPath: finalURL.path) {
            try? FileManager.default.removeItem(at: finalURL)
        }
        do {
            try FileManager.default.moveItem(at: partURL, to: finalURL)
        } catch {
            throw APKDownloadError.fileSystemError(error.localizedDescription)
        }
        return finalURL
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
}
