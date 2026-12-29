import CryptoKit
import Foundation
import Synchronization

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
    private let allowInsecureLoopback: Bool

    public init(
        session: URLSession? = nil,
        allowInsecureLoopback: Bool = false
    ) {
        self.allowInsecureLoopback = allowInsecureLoopback
        self.session = session ?? (allowInsecureLoopback
            ? TeleporterURLSession.makeEphemeralSession(requestTimeout: 60, resourceTimeout: 1800, allowInsecureLoopback: true)
            : TeleporterURLSession.downloadSession)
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
        guard TeleporterURLSession.isAllowedURL(url, allowInsecureLoopback: allowInsecureLoopback) else {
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

        let taskBox = Mutex<URLSessionDataTask?>(nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let delegate = StreamingAPKTaskDelegate(
                    url: url,
                    destinationURL: destinationURL,
                    requestedRangeOffset: requestedRangeOffset,
                    allowInsecureLoopback: allowInsecureLoopback,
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

private final class StreamingAPKTaskDelegate: NSObject, URLSessionDataDelegate {
    private struct State {
        var continuation: CheckedContinuation<APKDownloadOutcome, Error>?
        var fileHandle: FileHandle?
        var hasher = SHA256()
        var expectedLength: Int64?
        var totalWritten: Int64 = 0
        var progressThrottle = ProgressThrottle()
        var resumedFromBytes: Int64 = 0
        var responseMetadata = APKDownloadMetadata()
        var isNotModified = false
        var shouldDeletePartOnError = false
        var recordedError: Error?
    }

    private let url: URL
    private let destinationURL: URL
    private let requestedRangeOffset: Int64
    private let allowInsecureLoopback: Bool
    private let onMetadata: @Sendable (APKDownloadMetadata) -> Void
    private let onProgress: @Sendable (APKDownloadProgress) -> Void
    private let state: Mutex<State>

    init(
        url: URL,
        destinationURL: URL,
        requestedRangeOffset: Int64,
        allowInsecureLoopback: Bool,
        onMetadata: @escaping @Sendable (APKDownloadMetadata) -> Void,
        onProgress: @escaping @Sendable (APKDownloadProgress) -> Void,
        continuation: CheckedContinuation<APKDownloadOutcome, Error>
    ) {
        self.url = url
        self.destinationURL = destinationURL
        self.requestedRangeOffset = requestedRangeOffset
        self.allowInsecureLoopback = allowInsecureLoopback
        self.onMetadata = onMetadata
        self.onProgress = onProgress
        self.state = Mutex(State(continuation: continuation))
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              TeleporterURLSession.isAllowedURL(nextURL, allowInsecureLoopback: allowInsecureLoopback) else {
            state.withLock { $0.recordedError = APKDownloadError.insecureURL(request.url?.absoluteString ?? "") }
            completionHandler(nil)
            task.cancel()
            return
        }

        var sanitized = request
        if let originalHost = task.originalRequest?.url?.host?.lowercased(),
           let nextHost = nextURL.host?.lowercased(),
           originalHost != nextHost {
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
            sanitized.setValue(nil, forHTTPHeaderField: "PRIVATE-TOKEN")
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
            state.withLock { $0.recordedError = APKDownloadError.httpError(url: url.absoluteString, statusCode: -1) }
            completionHandler(.cancel)
            return
        }

        let etag = http.value(forHTTPHeaderField: "ETag")
        let lastModified = http.value(forHTTPHeaderField: "Last-Modified")

        if http.statusCode == 304 {
            state.withLock {
                $0.isNotModified = true
                $0.shouldDeletePartOnError = false
                $0.responseMetadata = APKDownloadMetadata(etag: etag, lastModified: lastModified, totalBytes: nil)
            }
            completionHandler(.allow)
            return
        }

        if http.statusCode == 416 && requestedRangeOffset > 0 {
            state.withLock {
                $0.recordedError = InternalResumeRetryError.rangeNotSatisfiable
                $0.shouldDeletePartOnError = true
            }
            completionHandler(.cancel)
            return
        }

        if http.statusCode == 206 && requestedRangeOffset > 0 {
            guard let contentRange = HTTPContentRange.parse(http.value(forHTTPHeaderField: "Content-Range")),
                  contentRange.start == requestedRangeOffset else {
                state.withLock {
                    $0.recordedError = InternalResumeRetryError.contentRangeMismatch
                    $0.shouldDeletePartOnError = true
                }
                completionHandler(.cancel)
                return
            }

            let resolvedTotal: Int64? = contentRange.total
                ?? (http.expectedContentLength > 0 ? requestedRangeOffset + http.expectedContentLength : nil)
            let meta = APKDownloadMetadata(etag: etag, lastModified: lastModified, totalBytes: resolvedTotal)

            do {
                let handle = try FileHandle(forUpdating: destinationURL)
                try handle.seekToEnd()
                state.withLock {
                    $0.fileHandle = handle
                    $0.resumedFromBytes = requestedRangeOffset
                    $0.totalWritten = requestedRangeOffset
                    $0.expectedLength = resolvedTotal
                    $0.responseMetadata = meta
                    $0.shouldDeletePartOnError = false
                }
                onMetadata(meta)
                onProgress(APKDownloadProgress(bytesWritten: requestedRangeOffset, totalBytes: resolvedTotal))
                completionHandler(.allow)
            } catch {
                state.withLock { $0.recordedError = APKDownloadError.fileSystemError(error.localizedDescription) }
                completionHandler(.cancel)
            }
            return
        }

        guard (200...299).contains(http.statusCode) else {
            state.withLock {
                $0.recordedError = APKDownloadError.httpError(url: url.absoluteString, statusCode: http.statusCode)
                $0.shouldDeletePartOnError = true
            }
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
            state.withLock {
                $0.fileHandle = handle
                $0.resumedFromBytes = 0
                $0.totalWritten = 0
                $0.expectedLength = resolvedTotal
                $0.responseMetadata = meta
                $0.shouldDeletePartOnError = false
            }
            onMetadata(meta)
            completionHandler(.allow)
        } catch {
            state.withLock { $0.recordedError = APKDownloadError.fileSystemError(error.localizedDescription) }
            completionHandler(.cancel)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }

        let (progressToEmit, shouldCancel) = state.withLock { state -> (APKDownloadProgress?, Bool) in
            guard state.recordedError == nil, let handle = state.fileHandle else { return (nil, false) }
            do {
                try handle.write(contentsOf: data)
            } catch {
                state.recordedError = APKDownloadError.fileSystemError(error.localizedDescription)
                state.shouldDeletePartOnError = true
                return (nil, true)
            }
            if state.resumedFromBytes == 0 {
                state.hasher.update(data: data)
            }
            state.totalWritten += Int64(data.count)
            guard state.progressThrottle.shouldEmit() else { return (nil, false) }
            return (APKDownloadProgress(bytesWritten: state.totalWritten, totalBytes: state.expectedLength), false)
        }

        if let progressToEmit {
            onProgress(progressToEmit)
        }
        if shouldCancel {
            dataTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let final = state.withLock { state in
            defer {
                state.continuation = nil
                state.fileHandle = nil
            }
            return state
        }
        try? final.fileHandle?.close()
        guard let cont = final.continuation else { return }

        let explicitError = final.recordedError
        let notModified = final.isNotModified
        let written = final.totalWritten
        let resumed = final.resumedFromBytes
        let expected = final.expectedLength
        let meta = final.responseMetadata
        let deleteOnError = final.shouldDeletePartOnError
        let incrementalDigest = (explicitError == nil && error == nil && !notModified && written > 0 && resumed == 0)
            ? final.hasher.finalize().map { String(format: "%02x", $0) }.joined()
            : nil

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
                finalDigest = try APKCacheManager.sha256File(at: destinationURL)
            } catch {
                cont.resume(throwing: APKDownloadError.fileSystemError(error.localizedDescription))
                return
            }
        }

        onProgress(APKDownloadProgress(bytesWritten: written, totalBytes: expected ?? written))
        cont.resume(returning: .downloaded(sha256: finalDigest, metadata: meta, resumedFromBytes: resumed))
    }
}
