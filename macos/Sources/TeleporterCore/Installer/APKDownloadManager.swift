import CryptoKit
import Foundation
import os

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

/// Streaming `URLSession` APK downloader that writes OS-sized chunks directly to disk
/// and computes SHA-256 incrementally while honoring Swift Task cancellation.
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
        try Task.checkCancellation()

        var request = URLRequest(url: url)
        request.httpMethod = "GET"

        let taskBox = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = StreamingAPKTaskDelegate(
                    url: url,
                    destinationURL: destinationURL,
                    onProgress: onProgress,
                    continuation: continuation
                )
                let task = session.dataTask(with: request)
                task.delegate = delegate
                taskBox.withLock { $0 = task }

                if Task.isCancelled {
                    task.cancel()
                    return
                }
                task.resume()
            }
        } onCancel: {
            let task = taskBox.withLock { $0 }
            task?.cancel()
        }
    }
}

private final class StreamingAPKTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let destinationURL: URL
    private let onProgress: @Sendable (APKDownloadProgress) -> Void
    private let lock = NSLock()

    private var continuation: CheckedContinuation<String, Error>?
    private var fileHandle: FileHandle?
    private var hasher = SHA256()
    private var expectedLength: Int64?
    private var totalWritten: Int64 = 0
    private var lastReported: Int64 = 0
    private var recordedError: Error?

    init(
        url: URL,
        destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void,
        continuation: CheckedContinuation<String, Error>
    ) {
        self.url = url
        self.destinationURL = destinationURL
        self.onProgress = onProgress
        self.continuation = continuation
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url, TeleporterURLSession.isAllowedURL(nextURL) else {
            lock.lock()
            recordedError = APKDownloadError.insecureURL(request.url?.absoluteString ?? "")
            lock.unlock()
            completionHandler(nil)
            task.cancel()
            return
        }

        var sanitized = request
        if let originalHost = task.originalRequest?.url?.host?.lowercased(),
           let nextHost = nextURL.host?.lowercased(),
           originalHost != nextHost {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(sanitized)
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            lock.lock()
            recordedError = APKDownloadError.httpError(url: url.absoluteString, statusCode: -1)
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        guard (200...299).contains(http.statusCode) else {
            lock.lock()
            recordedError = APKDownloadError.httpError(url: url.absoluteString, statusCode: http.statusCode)
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        do {
            let parent = destinationURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destinationURL)
            lock.lock()
            fileHandle = handle
            expectedLength = http.expectedContentLength > 0 ? http.expectedContentLength : nil
            lock.unlock()
            completionHandler(.allow)
        } catch {
            lock.lock()
            recordedError = APKDownloadError.fileSystemError(error.localizedDescription)
            lock.unlock()
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }

        var progressToEmit: APKDownloadProgress?
        var shouldCancel = false

        lock.lock()
        if recordedError == nil, let handle = fileHandle {
            do {
                try handle.write(contentsOf: data)
                hasher.update(data: data)
                totalWritten += Int64(data.count)
                if totalWritten - lastReported >= 65_536 {
                    lastReported = totalWritten
                    progressToEmit = APKDownloadProgress(bytesWritten: totalWritten, totalBytes: expectedLength)
                }
            } catch {
                recordedError = APKDownloadError.fileSystemError(error.localizedDescription)
                shouldCancel = true
            }
        }
        lock.unlock()

        if let progressToEmit {
            onProgress(progressToEmit)
        }
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let cont = continuation
        continuation = nil
        let handle = fileHandle
        fileHandle = nil
        let explicitError = recordedError
        let written = totalWritten
        let expected = expectedLength
        let digest = (explicitError == nil && error == nil && written > 0)
            ? hasher.finalize().map { String(format: "%02x", $0) }.joined()
            : nil
        lock.unlock()

        try? handle?.close()
        guard let cont else { return }

        if let explicitError {
            try? FileManager.default.removeItem(at: destinationURL)
            cont.resume(throwing: explicitError)
            return
        }
        if let error {
            try? FileManager.default.removeItem(at: destinationURL)
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                cont.resume(throwing: CancellationError())
            } else {
                cont.resume(throwing: error)
            }
            return
        }
        guard written > 0, let digest else {
            try? FileManager.default.removeItem(at: destinationURL)
            cont.resume(throwing: APKDownloadError.emptyDownload)
            return
        }

        onProgress(APKDownloadProgress(bytesWritten: written, totalBytes: expected ?? written))
        cont.resume(returning: digest)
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
