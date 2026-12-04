import Foundation
import zlib

public enum ZIPArchiveError: Error, Equatable, Sendable {
    case invalidArchive(String)
    case entryNotFound(String)
    case duplicateEntry(String)
    case entryTooLarge(name: String, size: Int, maxAllowed: Int)
    case unsupportedCompressionMethod(UInt16)
    case decompressionFailed(Int32)
    case crcMismatch(expected: UInt32, actual: UInt32)
    case sizeMismatch(expected: Int, actual: Int)
}

/// Read-only, bounds-checked ZIP archive reader used for F-Droid signed JARs and Android APKs.
public struct ZIPArchive: Sendable {
    /// Default cap on a single extracted entry's uncompressed size (128 MiB) to prevent ZIP bomb OOMs.
    public static let defaultMaxUncompressedSize = 128 * 1024 * 1024

    public struct Entry: Equatable, Sendable {
        public let name: String
        public let compressionMethod: UInt16
        public let crc32: UInt32
        public let compressedSize: Int
        public let uncompressedSize: Int
        public let localHeaderOffset: Int
    }

    private let data: Data
    public let entries: [Entry]
    private let entriesByName: [String: Entry]
    public let centralDirectoryOffset: Int
    public let endOfCentralDirectoryOffset: Int

    public init(data: Data) throws {
        self.data = data

        let eocdOffset = try Self.findEOCDOffset(in: data)
        self.endOfCentralDirectoryOffset = eocdOffset

        let totalEntriesRaw = Self.readUInt16(data, at: eocdOffset + 10)
        let cdSizeRaw = Self.readUInt32(data, at: eocdOffset + 12)
        let cdOffsetRaw = Self.readUInt32(data, at: eocdOffset + 16)
        guard totalEntriesRaw != 0xFFFF, cdSizeRaw != 0xFFFF_FFFF, cdOffsetRaw != 0xFFFF_FFFF else {
            throw ZIPArchiveError.invalidArchive("ZIP64 archives are not supported")
        }

        let totalEntries = Int(totalEntriesRaw)
        let cdSize = Int(cdSizeRaw)
        let cdOffset = Int(cdOffsetRaw)

        guard cdOffset >= 0, cdSize >= 0, cdOffset + cdSize <= eocdOffset else {
            throw ZIPArchiveError.invalidArchive("Central directory bounds exceed archive size")
        }
        self.centralDirectoryOffset = cdOffset

        var parsedEntries: [Entry] = []
        parsedEntries.reserveCapacity(totalEntries)
        var lookup: [String: Entry] = [:]
        lookup.reserveCapacity(totalEntries)

        var cursor = cdOffset
        let cdEnd = cdOffset + cdSize

        for _ in 0..<totalEntries {
            guard cursor + 46 <= cdEnd else {
                throw ZIPArchiveError.invalidArchive("Truncated central directory entry")
            }
            guard Self.readUInt32(data, at: cursor) == 0x0201_4b50 else {
                throw ZIPArchiveError.invalidArchive("Invalid central directory header signature")
            }

            let compressionMethod = Self.readUInt16(data, at: cursor + 10)
            let crc32 = Self.readUInt32(data, at: cursor + 16)
            let compressedSize = Int(Self.readUInt32(data, at: cursor + 20))
            let uncompressedSize = Int(Self.readUInt32(data, at: cursor + 24))
            let nameLen = Int(Self.readUInt16(data, at: cursor + 28))
            let extraLen = Int(Self.readUInt16(data, at: cursor + 30))
            let commentLen = Int(Self.readUInt16(data, at: cursor + 32))
            let localHeaderOffset = Int(Self.readUInt32(data, at: cursor + 42))

            let nameStart = cursor + 46
            let nextCursor = nameStart + nameLen + extraLen + commentLen
            guard nextCursor <= cdEnd else {
                throw ZIPArchiveError.invalidArchive("Central directory metadata exceeds bounds")
            }

            let nameData = data.subdata(in: nameStart..<(nameStart + nameLen))
            guard let name = String(data: nameData, encoding: .utf8) else {
                throw ZIPArchiveError.invalidArchive("Non-UTF8 ZIP entry name")
            }

            // Reject duplicate names to prevent Janus/ZIP-shadowing spoofing attacks in JARs/APKs.
            if lookup[name] != nil {
                throw ZIPArchiveError.duplicateEntry(name)
            }

            let entry = Entry(
                name: name,
                compressionMethod: compressionMethod,
                crc32: crc32,
                compressedSize: compressedSize,
                uncompressedSize: uncompressedSize,
                localHeaderOffset: localHeaderOffset
            )
            parsedEntries.append(entry)
            lookup[name] = entry
            cursor = nextCursor
        }

        self.entries = parsedEntries
        self.entriesByName = lookup
    }

    public func entry(named name: String) -> Entry? {
        entriesByName[name]
    }

    public func extractData(
        named name: String,
        maxUncompressedSize: Int = ZIPArchive.defaultMaxUncompressedSize
    ) throws -> Data {
        guard let entry = entriesByName[name] else {
            throw ZIPArchiveError.entryNotFound(name)
        }
        return try extractData(for: entry, maxUncompressedSize: maxUncompressedSize)
    }

    public func extractData(
        for entry: Entry,
        maxUncompressedSize: Int = ZIPArchive.defaultMaxUncompressedSize
    ) throws -> Data {
        guard entry.uncompressedSize >= 0, entry.uncompressedSize <= maxUncompressedSize else {
            throw ZIPArchiveError.entryTooLarge(
                name: entry.name,
                size: entry.uncompressedSize,
                maxAllowed: maxUncompressedSize
            )
        }

        let offset = entry.localHeaderOffset
        guard offset >= 0, offset + 30 <= centralDirectoryOffset else {
            throw ZIPArchiveError.invalidArchive("Local file header out of bounds")
        }
        guard Self.readUInt32(data, at: offset) == 0x0403_4b50 else {
            throw ZIPArchiveError.invalidArchive("Invalid local file header signature")
        }

        let nameLen = Int(Self.readUInt16(data, at: offset + 26))
        let extraLen = Int(Self.readUInt16(data, at: offset + 28))
        let dataStart = offset + 30 + nameLen + extraLen
        let dataEnd = dataStart + entry.compressedSize

        guard dataStart >= offset + 30, dataEnd <= centralDirectoryOffset else {
            throw ZIPArchiveError.invalidArchive("Compressed entry data out of bounds")
        }

        let compressed = data.subdata(in: dataStart..<dataEnd)
        let uncompressed: Data

        switch entry.compressionMethod {
        case 0:
            guard compressed.count <= maxUncompressedSize else {
                throw ZIPArchiveError.entryTooLarge(
                    name: entry.name,
                    size: compressed.count,
                    maxAllowed: maxUncompressedSize
                )
            }
            uncompressed = compressed
        case 8:
            uncompressed = try Self.inflateRawDeflate(
                compressed,
                maxSize: maxUncompressedSize,
                entryName: entry.name
            )
        default:
            throw ZIPArchiveError.unsupportedCompressionMethod(entry.compressionMethod)
        }

        guard uncompressed.count == entry.uncompressedSize else {
            throw ZIPArchiveError.sizeMismatch(expected: entry.uncompressedSize, actual: uncompressed.count)
        }

        let actualCRC = Self.computeCRC32(uncompressed)
        guard actualCRC == entry.crc32 else {
            throw ZIPArchiveError.crcMismatch(expected: entry.crc32, actual: actualCRC)
        }

        return uncompressed
    }

    private static func findEOCDOffset(in data: Data) throws -> Int {
        guard data.count >= 22 else {
            throw ZIPArchiveError.invalidArchive("Archive shorter than minimum EOCD size")
        }
        let minOffset = max(0, data.count - 22 - 65_535)
        for offset in stride(from: data.count - 22, through: minOffset, by: -1) {
            if readUInt32(data, at: offset) == 0x0605_4b50 {
                let commentLength = Int(readUInt16(data, at: offset + 20))
                if offset + 22 + commentLength == data.count {
                    return offset
                }
            }
        }
        throw ZIPArchiveError.invalidArchive("End of central directory record not found")
    }

    private static func inflateRawDeflate(_ input: Data, maxSize: Int, entryName: String) throws -> Data {
        var stream = z_stream()
        let initStatus = inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size))
        guard initStatus == Z_OK else {
            throw ZIPArchiveError.decompressionFailed(initStatus)
        }
        defer { inflateEnd(&stream) }

        var output = Data()
        let chunkSize = 65_536
        var chunkBuffer = [UInt8](repeating: 0, count: chunkSize)

        return try input.withUnsafeBytes { rawInput in
            guard let inBase = rawInput.bindMemory(to: Bytef.self).baseAddress else {
                throw ZIPArchiveError.decompressionFailed(Z_DATA_ERROR)
            }

            var inOffset = 0
            while true {
                let remainingIn = input.count - inOffset
                let sliceIn = min(remainingIn, Int(UInt32.max))
                stream.next_in = UnsafeMutablePointer(mutating: inBase.advanced(by: inOffset))
                stream.avail_in = uInt(sliceIn)

                var status: Int32 = Z_OK
                repeat {
                    let produced: Int = chunkBuffer.withUnsafeMutableBufferPointer { buf in
                        stream.next_out = buf.baseAddress
                        stream.avail_out = uInt(chunkSize)
                        status = inflate(&stream, Z_NO_FLUSH)
                        return chunkSize - Int(stream.avail_out)
                    }

                    if produced > 0 {
                        if output.count + produced > maxSize {
                            throw ZIPArchiveError.entryTooLarge(
                                name: entryName,
                                size: output.count + produced,
                                maxAllowed: maxSize
                            )
                        }
                        output.append(chunkBuffer, count: produced)
                    }

                    if status == Z_STREAM_END {
                        return output
                    }
                    if status != Z_OK && status != Z_BUF_ERROR {
                        throw ZIPArchiveError.decompressionFailed(status)
                    }
                } while stream.avail_out == 0

                let consumed = sliceIn - Int(stream.avail_in)
                inOffset += consumed
                if status == Z_BUF_ERROR || inOffset >= input.count {
                    throw ZIPArchiveError.decompressionFailed(status == Z_OK ? Z_DATA_ERROR : status)
                }
            }
        }
    }

    private static func computeCRC32(_ data: Data) -> UInt32 {
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: Bytef.self).baseAddress else { return 0 }
            return UInt32(zlib.crc32(0, ptr, uInt(data.count)))
        }
    }

    private static func readUInt16(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }
}
