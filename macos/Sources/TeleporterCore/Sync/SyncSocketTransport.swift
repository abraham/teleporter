import Darwin
import Foundation
import os

public struct SyncSocketRequest: Codable, Equatable, Sendable {
    public let method: String
    public let arg: String?
    public let sessionToken: String?
    public let expectedRevision: String?

    public init(
        method: String,
        arg: String? = nil,
        sessionToken: String? = nil,
        expectedRevision: String? = nil
    ) {
        self.method = method
        self.arg = arg
        self.sessionToken = sessionToken
        self.expectedRevision = expectedRevision
    }
}

public struct SyncSocketResponse: Codable, Equatable, Sendable {
    public let ok: Bool
    public let error: String?
    public let protocolVersion: Int?
    public let companionVersionCode: Int64?
    public let advancedProtectionEnabled: Bool?
    public let configBase64: String?
    public let appliedUpdatedAt: String?
    public let packagesBase64: String?
    public let sessionToken: String?
    public let configRevision: String?
    public let errorCode: String?

    public init(
        ok: Bool,
        error: String? = nil,
        protocolVersion: Int? = nil,
        companionVersionCode: Int64? = nil,
        advancedProtectionEnabled: Bool? = nil,
        configBase64: String? = nil,
        appliedUpdatedAt: String? = nil,
        packagesBase64: String? = nil,
        sessionToken: String? = nil,
        configRevision: String? = nil,
        errorCode: String? = nil
    ) {
        self.ok = ok
        self.error = error
        self.protocolVersion = protocolVersion
        self.companionVersionCode = companionVersionCode
        self.advancedProtectionEnabled = advancedProtectionEnabled
        self.configBase64 = configBase64
        self.appliedUpdatedAt = appliedUpdatedAt
        self.packagesBase64 = packagesBase64
        self.sessionToken = sessionToken
        self.configRevision = configRevision
        self.errorCode = errorCode
    }
}

/// 4-byte big-endian length-prefixed framing matching Android's `SyncSocketFraming`.
public enum SyncSocketFraming {
    public static let maxFrameBytes = 32 * 1024 * 1024

    public static func tokensMatch(_ expected: String, _ actual: String?) -> Bool {
        guard let actual, !expected.isEmpty else { return false }
        let lhs = Array(expected.utf8)
        let rhs = Array(actual.utf8)
        guard lhs.count == rhs.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<lhs.count {
            diff |= lhs[i] ^ rhs[i]
        }
        return diff == 0
    }

    public static func encodeFrame(_ payload: Data) throws -> Data {
        guard payload.count <= maxFrameBytes else {
            throw CompanionSyncError.socketFallbackFailed("Frame exceeds maximum size (\(payload.count) bytes)")
        }
        let len = UInt32(payload.count)
        var frame = Data(capacity: 4 + payload.count)
        frame.append(UInt8((len >> 24) & 0xFF))
        frame.append(UInt8((len >> 16) & 0xFF))
        frame.append(UInt8((len >> 8) & 0xFF))
        frame.append(UInt8(len & 0xFF))
        frame.append(payload)
        return frame
    }

    public static func decodeFrameLength(_ header: Data, maxBytes: Int = maxFrameBytes) throws -> Int {
        guard header.count == 4 else {
            throw CompanionSyncError.socketFallbackFailed("Truncated sync frame header (\(header.count) bytes)")
        }
        let length = (Int(header[header.startIndex]) << 24)
            | (Int(header[header.startIndex + 1]) << 16)
            | (Int(header[header.startIndex + 2]) << 8)
            | Int(header[header.startIndex + 3])
        guard length >= 0, length <= maxBytes else {
            throw CompanionSyncError.socketFallbackFailed("Invalid sync frame length: \(length)")
        }
        return length
    }
}

public protocol SyncSocketTransport: Sendable {
    func exchange(port: UInt16, request: SyncSocketRequest) async throws -> SyncSocketResponse
}

/// Loopback TCP client (`127.0.0.1:<ephemeralPort>`) that communicates over an `adb forward`
/// tunnel to Android's `localabstract:teleporter_sync` socket.
public struct LoopbackSyncSocketTransport: SyncSocketTransport {
    private let timeoutSeconds: Int

    public init(timeoutSeconds: Int = 30) {
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    private final class SocketLifecycleBox: Sendable {
        private struct State {
            var fd: Int32?
            var cancelled = false
        }

        private let state = OSAllocatedUnfairLock(initialState: State())

        func attach(_ fd: Int32) -> Bool {
            state.withLock { s in
                if s.cancelled {
                    return false
                }
                s.fd = fd
                return true
            }
        }

        func detach() {
            state.withLock { s in
                s.fd = nil
            }
        }

        func cancel() {
            let fdToShutdown = state.withLock { s -> Int32? in
                s.cancelled = true
                return s.fd
            }
            if let fdToShutdown {
                _ = Darwin.shutdown(fdToShutdown, SHUT_RDWR)
            }
        }
    }

    public func exchange(port: UInt16, request: SyncSocketRequest) async throws -> SyncSocketResponse {
        try Task.checkCancellation()
        let requestData: Data
        do {
            requestData = try JSONEncoder().encode(request)
        } catch {
            throw CompanionSyncError.decodingFailed(error.localizedDescription)
        }
        let framedRequest = try SyncSocketFraming.encodeFrame(requestData)
        let timeout = timeoutSeconds
        let lifecycle = SocketLifecycleBox()

        let responseData: Data = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    do {
                        let payload = try Self.performExchange(
                            port: port,
                            framedRequest: framedRequest,
                            timeoutSeconds: timeout,
                            lifecycle: lifecycle
                        )
                        continuation.resume(returning: payload)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        } onCancel: {
            lifecycle.cancel()
        }

        do {
            return try JSONDecoder().decode(SyncSocketResponse.self, from: responseData)
        } catch {
            throw CompanionSyncError.decodingFailed("Failed to decode sync socket response: \(error.localizedDescription)")
        }
    }

    private static func performExchange(
        port: UInt16,
        framedRequest: Data,
        timeoutSeconds: Int,
        lifecycle: SocketLifecycleBox
    ) throws -> Data {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw CompanionSyncError.socketFallbackFailed("socket() failed: \(String(cString: strerror(errno)))")
        }
        defer {
            lifecycle.detach()
            _ = Darwin.close(fd)
        }
        guard lifecycle.attach(fd) else {
            throw CancellationError()
        }

        var noSigPipe: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connectResult == 0 else {
            throw CompanionSyncError.socketFallbackFailed("connect(127.0.0.1:\(port)) failed: \(String(cString: strerror(errno)))")
        }

        try writeAll(fd: fd, data: framedRequest)
        let header = try readExact(fd: fd, count: 4)
        let bodyLength = try SyncSocketFraming.decodeFrameLength(header)
        return try readExact(fd: fd, count: bodyLength)
    }

    private static func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else { return }
            var totalSent = 0
            while totalSent < data.count {
                let sent = Darwin.send(fd, basePtr.advanced(by: totalSent), data.count - totalSent, 0)
                if sent < 0 {
                    if errno == EINTR { continue }
                    throw CompanionSyncError.socketFallbackFailed("send() failed: \(String(cString: strerror(errno)))")
                }
                if sent == 0 {
                    throw CompanionSyncError.socketFallbackFailed("Peer closed socket during write")
                }
                totalSent += sent
            }
        }
    }

    private static func readExact(fd: Int32, count: Int) throws -> Data {
        guard count > 0 else { return Data() }
        var buffer = Data(count: count)
        try buffer.withUnsafeMutableBytes { rawBuffer in
            guard let basePtr = rawBuffer.baseAddress else { return }
            var totalRead = 0
            while totalRead < count {
                let n = Darwin.recv(fd, basePtr.advanced(by: totalRead), count - totalRead, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw CompanionSyncError.socketFallbackFailed("recv() failed: \(String(cString: strerror(errno)))")
                }
                if n == 0 {
                    throw CompanionSyncError.socketFallbackFailed("Unexpected EOF after \(totalRead) of \(count) bytes")
                }
                totalRead += n
            }
        }
        return buffer
    }
}
