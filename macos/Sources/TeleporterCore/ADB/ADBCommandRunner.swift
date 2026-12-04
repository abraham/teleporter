import Foundation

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

/// Safe `Foundation.Process` runner for `adb` that passes explicit `[String]` argument arrays
/// (never `/bin/sh -c`) and drains stdout/stderr concurrently to avoid pipe-buffer deadlocks
/// on large outputs like `dumpsys package packages`.
public struct ADBProcessRunner: ADBExecuting {
    private let overrideADBPath: String?

    public init(overrideADBPath: String? = nil) {
        self.overrideADBPath = overrideADBPath
    }

    public func resolveADBPath() throws -> String {
        guard let path = ADBLocator.locate(overridePath: overrideADBPath) else {
            throw ADBError.adbNotFound
        }
        return path
    }

    public func run(arguments: [String]) async throws -> ADBProcessResult {
        let adbPath = try resolveADBPath()

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = URL(fileURLWithPath: adbPath)
                process.arguments = arguments

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                process.standardOutput = stdoutPipe
                process.standardError = stderrPipe

                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: ADBError.processLaunchFailed(error.localizedDescription))
                    return
                }

                // Drain stdout and stderr concurrently so large dumpsys outputs never fill the 64 KB pipe buffer.
                final class DataBox: @unchecked Sendable {
                    var data = Data()
                }
                let outBox = DataBox()
                let errBox = DataBox()
                let group = DispatchGroup()

                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    outBox.data = (try? stdoutPipe.fileHandleForReading.readToEnd()) ?? Data()
                    group.leave()
                }

                group.enter()
                DispatchQueue.global(qos: .userInitiated).async {
                    errBox.data = (try? stderrPipe.fileHandleForReading.readToEnd()) ?? Data()
                    group.leave()
                }

                process.waitUntilExit()
                group.wait()

                let stdout = String(data: outBox.data, encoding: .utf8) ?? ""
                let stderr = String(data: errBox.data, encoding: .utf8) ?? ""
                continuation.resume(returning: ADBProcessResult(
                    exitCode: process.terminationStatus,
                    stdout: stdout,
                    stderr: stderr
                ))
            }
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

/// Long-lived live USB device monitor using `adb track-devices -l` (4-hex-digit length-prefixed frames).
public struct ADBDeviceTracker: Sendable {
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

                let handle = stdoutPipe.fileHandleForReading
                var decoder = ADBTrackDevicesFrameDecoder()
                do {
                    while let chunk = try handle.read(upToCount: 4096), !chunk.isEmpty {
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
