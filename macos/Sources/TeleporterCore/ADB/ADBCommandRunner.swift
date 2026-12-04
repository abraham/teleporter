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
                do {
                    while true {
                        guard let lengthBytes = try Self.readExact(count: 4, from: handle) else {
                            break
                        }
                        guard let lengthHex = String(data: lengthBytes, encoding: .ascii),
                              let payloadLength = Int(lengthHex, radix: 16) else {
                            continuation.finish(throwing: ADBError.processLaunchFailed("Malformed adb track-devices frame header"))
                            return
                        }

                        if payloadLength == 0 {
                            continuation.yield([])
                            continue
                        }

                        guard let payloadData = try Self.readExact(count: payloadLength, from: handle) else {
                            break
                        }
                        let payload = String(data: payloadData, encoding: .utf8) ?? ""
                        continuation.yield(ADBParsers.parseDevicesList(payload))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }

    private static func readExact(count: Int, from handle: FileHandle) throws -> Data? {
        var buffer = Data()
        buffer.reserveCapacity(count)
        while buffer.count < count {
            guard let chunk = try handle.read(upToCount: count - buffer.count), !chunk.isEmpty else {
                return nil
            }
            buffer.append(chunk)
        }
        return buffer
    }
}
