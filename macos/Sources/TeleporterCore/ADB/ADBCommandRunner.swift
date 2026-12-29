import Darwin
import Foundation
import Synchronization

public struct ADBProcessResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public protocol ADBExecuting: Sendable {
    func run(arguments: [String]) async throws -> ADBProcessResult
}

private final class ProcessLifecycleBox: Sendable {
    private struct State {
        var process: Process?
        var isCancelled = false
        var isTimedOut = false
    }

    private let state = Mutex(State())

    func attach(_ process: Process) -> Bool {
        state.withLock { s in
            if s.isCancelled {
                return false
            }
            s.process = process
            return true
        }
    }

    func cancel() {
        let proc: Process? = state.withLock { s in
            s.isCancelled = true
            return s.process
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    func markTimedOut() {
        let proc: Process? = state.withLock { s in
            guard !s.isCancelled else { return nil }
            s.isTimedOut = true
            return s.process
        }
        if let proc, proc.isRunning {
            proc.terminate()
        }
    }

    var isCancelled: Bool {
        state.withLock { $0.isCancelled }
    }

    var isTimedOut: Bool {
        state.withLock { $0.isTimedOut }
    }
}

/// Safe `Foundation.Process` runner for `adb` that passes explicit `[String]` argument arrays
/// (never `/bin/sh -c`), drains stdout/stderr concurrently to avoid pipe-buffer deadlocks,
/// honors Swift Task cancellation, and enforces a per-command timeout.
public struct ADBProcessRunner: ADBExecuting {
    private let overrideADBPath: String?
    private let timeoutSeconds: TimeInterval

    public init(overrideADBPath: String? = nil, timeoutSeconds: TimeInterval = 120) {
        self.overrideADBPath = overrideADBPath
        self.timeoutSeconds = max(1, timeoutSeconds)
    }

    public func resolveADBPath() throws -> String {
        guard let path = ADBLocator.locate(overridePath: overrideADBPath) else {
            throw ADBError.adbNotFound
        }
        return path
    }

    public func run(arguments: [String]) async throws -> ADBProcessResult {
        try Task.checkCancellation()
        let adbPath = try resolveADBPath()
        let timeout = timeoutSeconds
        let lifecycle = ProcessLifecycleBox()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: adbPath)
                    process.arguments = arguments

                    let stdoutPipe = Pipe()
                    let stderrPipe = Pipe()
                    process.standardOutput = stdoutPipe
                    process.standardError = stderrPipe

                    guard lifecycle.attach(process) else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }

                    do {
                        try process.run()
                    } catch {
                        continuation.resume(throwing: ADBError.processLaunchFailed(error.localizedDescription))
                        return
                    }

                    let timeoutItem = DispatchWorkItem {
                        lifecycle.markTimedOut()
                    }
                    DispatchQueue.global(qos: .utility).asyncAfter(
                        deadline: .now() + timeout,
                        execute: timeoutItem
                    )

                    // Drain stdout and stderr concurrently so large dumpsys outputs never fill the 64 KB pipe buffer.
                    final class DataBox: Sendable {
                        let data = Mutex(Data())
                    }
                    let outBox = DataBox()
                    let errBox = DataBox()
                    let group = DispatchGroup()

                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let output = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
                        outBox.data.withLock { $0 = output }
                        try? stdoutPipe.fileHandleForReading.close()
                        group.leave()
                    }

                    group.enter()
                    DispatchQueue.global(qos: .userInitiated).async {
                        let output = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
                        errBox.data.withLock { $0 = output }
                        try? stderrPipe.fileHandleForReading.close()
                        group.leave()
                    }

                    process.waitUntilExit()
                    timeoutItem.cancel()
                    group.wait()

                    if lifecycle.isCancelled {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    if lifecycle.isTimedOut {
                        continuation.resume(throwing: ADBError.timedOut(arguments: arguments, seconds: Int(timeout)))
                        return
                    }

                    let stdout = String(data: outBox.data.withLock { $0 }, encoding: .utf8) ?? ""
                    let stderr = String(data: errBox.data.withLock { $0 }, encoding: .utf8) ?? ""
                    continuation.resume(returning: ADBProcessResult(
                        exitCode: process.terminationStatus,
                        stdout: stdout,
                        stderr: stderr
                    ))
                }
            }
        } onCancel: {
            lifecycle.cancel()
        }
    }
}

/// Incremental decoder for `adb track-devices -l` 4-hex-digit length-prefixed UTF-8 frames.
public struct ADBTrackDevicesFrameDecoder: Sendable {
    private var buffer = Data()

    public init() {}

    /// Feeds arbitrary bytes read from `adb track-devices -l` stdout and returns every complete
    /// device-list snapshot decoded so far.
    public mutating func feed(_ chunk: Data) throws -> [[ADBDevice]] {
        buffer.append(chunk)
        var snapshots: [[ADBDevice]] = []

        while buffer.count >= 4 {
            let headerData = buffer.prefix(4)
            guard let lengthHex = String(data: headerData, encoding: .ascii),
                  let payloadLength = Int(lengthHex, radix: 16),
                  payloadLength >= 0 else {
                throw ADBError.processLaunchFailed("Malformed adb track-devices frame header")
            }

            let frameTotal = 4 + payloadLength
            guard buffer.count >= frameTotal else {
                break
            }

            if payloadLength == 0 {
                snapshots.append([])
            } else {
                let start = buffer.index(buffer.startIndex, offsetBy: 4)
                let end = buffer.index(start, offsetBy: payloadLength)
                let payload = String(data: buffer[start..<end], encoding: .utf8) ?? ""
                snapshots.append(ADBParsers.parseDevicesList(payload))
            }
            buffer.removeFirst(frameTotal)
        }

        return snapshots
    }
}

/// Streams live connected USB device snapshots from `adb track-devices -l`.
public protocol ADBDeviceTracking: Sendable {
    func trackDevices() -> AsyncThrowingStream<[ADBDevice], Error>
}

/// Long-lived live USB device monitor using `adb track-devices -l` (4-hex-digit length-prefixed frames).
public struct ADBDeviceTracker: ADBDeviceTracking {
    private let overrideADBPath: String?

    public init(overrideADBPath: String? = nil) {
        self.overrideADBPath = overrideADBPath
    }

    public func trackDevices() -> AsyncThrowingStream<[ADBDevice], Error> {
        let overridePath = overrideADBPath
        return AsyncThrowingStream { continuation in
            guard let adbPath = ADBLocator.locate(overridePath: overridePath) else {
                continuation.finish(throwing: ADBError.adbNotFound)
                return
            }

            let process = Process()
            process.executableURL = URL(fileURLWithPath: adbPath)
            process.arguments = ["track-devices", "-l"]

            let stdoutPipe = Pipe()
            let stderrPipe = Pipe()
            process.standardOutput = stdoutPipe
            process.standardError = stderrPipe

            continuation.onTermination = { @Sendable _ in
                if process.isRunning {
                    process.terminate()
                }
            }

            DispatchQueue.global(qos: .utility).async {
                do {
                    try process.run()
                } catch {
                    continuation.finish(throwing: ADBError.processLaunchFailed(error.localizedDescription))
                    return
                }

                // Drain stderr in the background so verbose adb warnings never fill the pipe buffer.
                let stderrHandle = stderrPipe.fileHandleForReading
                DispatchQueue.global(qos: .utility).async {
                    _ = try? stderrHandle.readToEnd()
                    try? stderrHandle.close()
                }

                let handle = stdoutPipe.fileHandleForReading
                defer {
                    try? handle.close()
                    if process.isRunning {
                        process.terminate()
                    }
                    process.waitUntilExit()
                }

                var decoder = ADBTrackDevicesFrameDecoder()
                let fd = handle.fileDescriptor
                var rawBuffer = [UInt8](repeating: 0, count: 4096)
                do {
                    while true {
                        let bytesRead = Darwin.read(fd, &rawBuffer, rawBuffer.count)
                        if bytesRead < 0 {
                            if errno == EINTR { continue }
                            break
                        }
                        if bytesRead == 0 {
                            break
                        }
                        let chunk = Data(rawBuffer[0..<bytesRead])
                        for snapshot in try decoder.feed(chunk) {
                            continuation.yield(snapshot)
                        }
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}
