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

public struct APKDownloadMetadata: Codable, Equatable, Sendable {
    public let etag: String?
    public let lastModified: String?
    public let totalBytes: Int64?

    public init(etag: String? = nil, lastModified: String? = nil, totalBytes: Int64? = nil) {
        self.etag = etag
        self.lastModified = lastModified
        self.totalBytes = totalBytes
    }

    /// Returns a valid RFC 9110 `If-Range` validator (strong ETag preferred, else Last-Modified).
    public var ifRangeValidator: String? {
        if let etag = etag?.trimmingCharacters(in: .whitespacesAndNewlines),
           !etag.isEmpty,
           !etag.hasPrefix("W/"),
           !etag.hasPrefix("w/") {
            return etag
        }
        if let lastModified = lastModified?.trimmingCharacters(in: .whitespacesAndNewlines),
           !lastModified.isEmpty {
            return lastModified
        }
        return nil
    }
}

public enum APKDownloadOutcome: Equatable, Sendable {
    case downloaded(sha256: String, metadata: APKDownloadMetadata, resumedFromBytes: Int64)
    case notModified(metadata: APKDownloadMetadata)
}

public struct HTTPContentRange: Equatable, Sendable {
    public let start: Int64
    public let end: Int64
    public let total: Int64?

    /// Parses RFC 9110 `Content-Range: bytes <start>-<end>/<total|*>`.
    public static func parse(_ raw: String?) -> HTTPContentRange? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes ") else { return nil }
        let spec = trimmed.dropFirst("bytes ".count).trimmingCharacters(in: .whitespaces)
        let slashParts = spec.split(separator: "/", maxSplits: 1)
        guard slashParts.count == 2 else { return nil }
        let dashParts = slashParts[0].split(separator: "-", maxSplits: 1)
        guard dashParts.count == 2,
              let start = Int64(dashParts[0]),
              let end = Int64(dashParts[1]),
              start >= 0,
              end >= start else {
            return nil
        }
        let totalStr = String(slashParts[1]).trimmingCharacters(in: .whitespaces)
        let total: Int64?
        if totalStr == "*" {
            total = nil
        } else if let parsedTotal = Int64(totalStr), parsedTotal > end {
            total = parsedTotal
        } else {
            return nil
        }
        return HTTPContentRange(start: start, end: end, total: total)
    }
}

public protocol APKStreamingDownloader: Sendable {
    /// Downloads `url` to `destinationURL`, invoking `onProgress` as chunks arrive,
    /// and returns the computed lowercase SHA-256 hex digest of the downloaded file.
    func download(
        from url: URL,
        to destinationURL: URL,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> String

    /// Downloads `url` with optional HTTP `Range`/`If-Range` resume and `If-None-Match` ETag validation.
    func downloadResumable(
        from url: URL,
        to destinationURL: URL,
        existingBytes: Int64,
        resumeMetadata: APKDownloadMetadata?,
        ifNoneMatch: String?,
        allowUnvalidatedRange: Bool,
        onMetadata: @escaping @Sendable (APKDownloadMetadata) -> Void,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> APKDownloadOutcome
}

public extension APKStreamingDownloader {
    func downloadResumable(
        from url: URL,
        to destinationURL: URL,
        existingBytes: Int64,
        resumeMetadata: APKDownloadMetadata?,
        ifNoneMatch: String?,
        allowUnvalidatedRange: Bool,
        onMetadata: @escaping @Sendable (APKDownloadMetadata) -> Void,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> APKDownloadOutcome {
        let sha = try await download(from: url, to: destinationURL, onProgress: onProgress)
        return .downloaded(sha256: sha, metadata: APKDownloadMetadata(), resumedFromBytes: 0)
    }
}

/// Streaming `URLSession` APK downloader supporting HTTP `ETag` (`If-None-Match` / `304`),
/// `Range` + `If-Range` (`206 Partial Content`) resume, `416` recovery, incremental SHA-256,
/// and Swift Task cancellation.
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
        let outcome = try await downloadResumable(
            from: url,
            to: destinationURL,
            existingBytes: 0,
            resumeMetadata: nil,
            ifNoneMatch: nil,
            allowUnvalidatedRange: false,
            onMetadata: { _ in },
            onProgress: onProgress
        )
        switch outcome {
        case let .downloaded(sha256, _, _):
            return sha256
        case .notModified:
            throw APKDownloadError.httpError(url: url.absoluteString, statusCode: 304)
        }
    }

    public func downloadResumable(
        from url: URL,
        to destinationURL: URL,
        existingBytes: Int64,
        resumeMetadata: APKDownloadMetadata?,
        ifNoneMatch: String?,
        allowUnvalidatedRange: Bool,
        onMetadata: @escaping @Sendable (APKDownloadMetadata) -> Void,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> APKDownloadOutcome {
        guard TeleporterURLSession.isAllowedURL(url) else {
            throw APKDownloadError.insecureURL(url.absoluteString)
        }
        try Task.checkCancellation()

        let ifRange = resumeMetadata?.ifRangeValidator
        let canAttemptRange = existingBytes > 0 && (ifRange != nil || allowUnvalidatedRange)

        do {
            return try await performAttempt(
                url: url,
                destinationURL: destinationURL,
                requestedRangeOffset: canAttemptRange ? existingBytes : 0,
                ifRangeValidator: canAttemptRange ? ifRange : nil,
                ifNoneMatch: canAttemptRange ? nil : ifNoneMatch,
                onMetadata: onMetadata,
                onProgress: onProgress
            )
        } catch let retryable as InternalResumeRetryError {
            // 416 Range Not Satisfiable or mismatched Content-Range -> clear stale partial and retry cleanly from 0.
            _ = retryable
            try? FileManager.default.removeItem(at: destinationURL)
            return try await performAttempt(
                url: url,
                destinationURL: destinationURL,
                requestedRangeOffset: 0,
                ifRangeValidator: nil,
                ifNoneMatch: ifNoneMatch,
                onMetadata: onMetadata,
                onProgress: onProgress
            )
        }
    }

    private func performAttempt(
        url: URL,
        destinationURL: URL,
        requestedRangeOffset: Int64,
        ifRangeValidator: String?,
        ifNoneMatch: String?,
        onMetadata: @escaping @Sendable (APKDownloadMetadata) -> Void,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void
    ) async throws -> APKDownloadOutcome {
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData

        if requestedRangeOffset > 0 {
            request.setValue("bytes=\(requestedRangeOffset)-", forHTTPHeaderField: "Range")
            if let ifRangeValidator {
                request.setValue(ifRangeValidator, forHTTPHeaderField: "If-Range")
            }
        } else if let ifNoneMatch, !ifNoneMatch.isEmpty {
            request.setValue(ifNoneMatch, forHTTPHeaderField: "If-None-Match")
        }

        let taskBox = OSAllocatedUnfairLock<URLSessionDataTask?>(initialState: nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = StreamingAPKTaskDelegate(
                    url: url,
                    destinationURL: destinationURL,
                    requestedRangeOffset: requestedRangeOffset,
                    onMetadata: onMetadata,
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

private enum InternalResumeRetryError: Error {
    case rangeNotSatisfiable
    case contentRangeMismatch
}

private final class StreamingAPKTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let url: URL
    private let destinationURL: URL
    private let requestedRangeOffset: Int64
    private let onMetadata: @Sendable (APKDownloadMetadata) -> Void
    private let onProgress: @Sendable (APKDownloadProgress) -> Void
    private let lock = NSLock()

    private var continuation: CheckedContinuation<APKDownloadOutcome, Error>?
    private var fileHandle: FileHandle?
    private var hasher = SHA256()
    private var expectedLength: Int64?
    private var totalWritten: Int64 = 0
    private var lastReported: Int64 = 0
    private var resumedFromBytes: Int64 = 0
    private var responseMetadata = APKDownloadMetadata()
    private var isNotModified = false
    private var shouldDeletePartOnError = false
    private var recordedError: Error?

    init(
        url: URL,
        destinationURL: URL,
        requestedRangeOffset: Int64,
        onMetadata: @escaping @Sendable (APKDownloadMetadata) -> Void,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void,
        continuation: CheckedContinuation<APKDownloadOutcome, Error>
    ) {
        self.url = url
        self.destinationURL = destinationURL
        self.requestedRangeOffset = requestedRangeOffset
        self.onMetadata = onMetadata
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

        let etag = http.value(forHTTPHeaderField: "ETag")
        let lastModified = http.value(forHTTPHeaderField: "Last-Modified")

        if http.statusCode == 304 {
            lock.lock()
            isNotModified = true
            shouldDeletePartOnError = false
            responseMetadata = APKDownloadMetadata(etag: etag, lastModified: lastModified, totalBytes: nil)
            lock.unlock()
            completionHandler(.allow)
            return
        }

        if http.statusCode == 416 && requestedRangeOffset > 0 {
            lock.lock()
            recordedError = InternalResumeRetryError.rangeNotSatisfiable
            shouldDeletePartOnError = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        if http.statusCode == 206 && requestedRangeOffset > 0 {
            guard let contentRange = HTTPContentRange.parse(http.value(forHTTPHeaderField: "Content-Range")),
                  contentRange.start == requestedRangeOffset else {
                lock.lock()
                recordedError = InternalResumeRetryError.contentRangeMismatch
                shouldDeletePartOnError = true
                lock.unlock()
                completionHandler(.cancel)
                return
            }

            let resolvedTotal: Int64? = contentRange.total
                ?? (http.expectedContentLength > 0 ? requestedRangeOffset + http.expectedContentLength : nil)
            let meta = APKDownloadMetadata(etag: etag, lastModified: lastModified, totalBytes: resolvedTotal)

            do {
                let handle = try FileHandle(forUpdating: destinationURL)
                try handle.seekToEnd()
                lock.lock()
                fileHandle = handle
                resumedFromBytes = requestedRangeOffset
                totalWritten = requestedRangeOffset
                lastReported = requestedRangeOffset
                expectedLength = resolvedTotal
                responseMetadata = meta
                shouldDeletePartOnError = false // Preserve partial progress on mid-stream disconnect/cancel.
                lock.unlock()
                onMetadata(meta)
                onProgress(APKDownloadProgress(bytesWritten: requestedRangeOffset, totalBytes: resolvedTotal))
                completionHandler(.allow)
            } catch {
                lock.lock()
                recordedError = APKDownloadError.fileSystemError(error.localizedDescription)
                lock.unlock()
                completionHandler(.cancel)
            }
            return
        }

        guard (200...299).contains(http.statusCode) else {
            lock.lock()
            recordedError = APKDownloadError.httpError(url: url.absoluteString, statusCode: http.statusCode)
            shouldDeletePartOnError = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }

        let resolvedTotal: Int64? = http.expectedContentLength > 0 ? http.expectedContentLength : nil
        let meta = APKDownloadMetadata(etag: etag, lastModified: lastModified, totalBytes: resolvedTotal)

        do {
            let parent = destinationURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
            FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
            let handle = try FileHandle(forWritingTo: destinationURL)
            lock.lock()
            fileHandle = handle
            resumedFromBytes = 0
            totalWritten = 0
            lastReported = 0
            expectedLength = resolvedTotal
            responseMetadata = meta
            shouldDeletePartOnError = false // Preserve partial file once bytes start arriving.
            lock.unlock()
            onMetadata(meta)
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
                if resumedFromBytes == 0 {
                    hasher.update(data: data)
                }
                totalWritten += Int64(data.count)
                if totalWritten - lastReported >= 65_536 {
                    lastReported = totalWritten
                    progressToEmit = APKDownloadProgress(bytesWritten: totalWritten, totalBytes: expectedLength)
                }
            } catch {
                recordedError = APKDownloadError.fileSystemError(error.localizedDescription)
                shouldDeletePartOnError = true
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
        let notModified = isNotModified
        let written = totalWritten
        let resumed = resumedFromBytes
        let expected = expectedLength
        let meta = responseMetadata
        let deleteOnError = shouldDeletePartOnError
        let incrementalDigest = (explicitError == nil && error == nil && !notModified && written > 0 && resumed == 0)
            ? hasher.finalize().map { String(format: "%02x", $0) }.joined()
            : nil
        lock.unlock()

        try? handle?.close()
        guard let cont else { return }

        if notModified && explicitError == nil && error == nil {
            cont.resume(returning: .notModified(metadata: meta))
            return
        }

        if let explicitError {
            if deleteOnError || (written == 0 && requestedRangeOffset == 0) {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            cont.resume(throwing: explicitError)
            return
        }
        if let error {
            // Keep partial file when bytes already exist on disk so the next attempt resumes cleanly.
            if deleteOnError || (written == 0 && requestedRangeOffset == 0) {
                try? FileManager.default.removeItem(at: destinationURL)
            }
            let nsErr = error as NSError
            if nsErr.domain == NSURLErrorDomain && nsErr.code == NSURLErrorCancelled {
                cont.resume(throwing: CancellationError())
            } else {
                cont.resume(throwing: error)
            }
            return
        }
        guard written > 0 else {
            try? FileManager.default.removeItem(at: destinationURL)
            cont.resume(throwing: APKDownloadError.emptyDownload)
            return
        }

        let finalDigest: String
        if let incrementalDigest {
            finalDigest = incrementalDigest
        } else {
            do {
                finalDigest = try APKDownloadManager.sha256File(at: destinationURL)
            } catch {
                cont.resume(throwing: APKDownloadError.fileSystemError(error.localizedDescription))
                return
            }
        }

        onProgress(APKDownloadProgress(bytesWritten: written, totalBytes: expected ?? written))
        cont.resume(returning: .downloaded(sha256: finalDigest, metadata: meta, resumedFromBytes: resumed))
    }
}

private struct CachedETagEntry: Codable {
    let url: String
    let etag: String
    let sha256: String
}

/// Manages APK downloads, HTTP `ETag` (`304`) & `Range`/`If-Range` (`206`) resume,
/// SHA-256 checksum verification, cache reuse, and LRU disk pruning.
public actor APKDownloadManager {
    private let cacheDirectory: URL
    private let downloader: any APKStreamingDownloader
    private var activeURLKeys: Set<String> = []
    private var urlWaiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    public init(
        cacheDirectory: URL,
        downloader: any APKStreamingDownloader = URLSessionAPKDownloader()
    ) {
        self.cacheDirectory = cacheDirectory
        self.downloader = downloader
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
        guard TeleporterURLSession.isAllowedURL(url) else {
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
            // Remove resume metadata if the downloader deleted the part file (e.g. HTTP 404/403).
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
            // If another task already cached the exact same verified SHA-256 file, reuse it without unlinking underneath readers.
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

        var removedURLs: Set<URL> = []
        for entry in entries where totalSize > maxBytes {
            try? FileManager.default.removeItem(at: entry.url)
            removedURLs.insert(entry.url)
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
