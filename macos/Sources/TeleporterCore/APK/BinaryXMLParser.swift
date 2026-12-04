import Foundation

public enum BinaryXMLError: Error, Equatable, Sendable {
    case invalidHeader
    case truncatedData
    case invalidStringPool
    case missingManifestElement
    case missingPackageName
    case missingVersionCode
}

public struct APKManifestInfo: Equatable, Sendable {
    public let packageName: String
    public let versionCode: Int64
    public let versionName: String?
    public let minSdkVersion: Int?
    public let targetSdkVersion: Int?
    public let maxSdkVersion: Int?

    public init(
        packageName: String,
        versionCode: Int64,
        versionName: String?,
        minSdkVersion: Int?,
        targetSdkVersion: Int?,
        maxSdkVersion: Int?
    ) {
        self.packageName = packageName
        self.versionCode = versionCode
        self.versionName = versionName
        self.minSdkVersion = minSdkVersion
        self.targetSdkVersion = targetSdkVersion
        self.maxSdkVersion = maxSdkVersion
    }
}

/// Pure-Swift parser for compiled Android binary XML (`AndroidManifest.xml` / AXML).
public enum BinaryXMLParser {
    private static let resXMLType: UInt16 = 0x0003
    private static let resStringPoolType: UInt16 = 0x0001
    private static let resXMLResourceMapType: UInt16 = 0x0180
    private static let resXMLStartElementType: UInt16 = 0x0102

    // Standard Android attribute resource IDs (`android.R.attr.*`).
    private static let attrVersionCode: UInt32 = 0x0101_021B
    private static let attrVersionCodeMajor: UInt32 = 0x0101_0576
    private static let attrVersionName: UInt32 = 0x0101_021C
    private static let attrMinSdkVersion: UInt32 = 0x0101_020C
    private static let attrTargetSdkVersion: UInt32 = 0x0101_0270
    private static let attrMaxSdkVersion: UInt32 = 0x0101_0271

    private static let typeString: UInt8 = 0x03
    private static let typeIntDec: UInt8 = 0x10
    private static let typeIntHex: UInt8 = 0x11

    public static func parseManifest(from data: Data) throws -> APKManifestInfo {
        guard data.count >= 8 else { throw BinaryXMLError.truncatedData }
        let rootType = readUInt16(data, at: 0)
        let rootHeaderSize = Int(readUInt16(data, at: 2))
        let rootChunkSize = Int(readUInt32(data, at: 4))
        guard rootType == resXMLType, rootHeaderSize >= 8, rootChunkSize <= data.count else {
            throw BinaryXMLError.invalidHeader
        }

        var strings: [String] = []
        var resourceIDs: [UInt32] = []

        var foundManifest = false
        var packageName: String?
        var versionCodeLow: Int32?
        var versionCodeMajor: Int32?
        var versionName: String?
        var minSdkVersion: Int?
        var targetSdkVersion: Int?
        var maxSdkVersion: Int?

        var offset = rootHeaderSize
        while offset + 8 <= rootChunkSize {
            let chunkType = readUInt16(data, at: offset)
            let headerSize = Int(readUInt16(data, at: offset + 2))
            let chunkSize = Int(readUInt32(data, at: offset + 4))
            guard chunkSize >= 8, headerSize >= 8, offset + chunkSize <= rootChunkSize else {
                throw BinaryXMLError.truncatedData
            }

            switch chunkType {
            case resStringPoolType:
                strings = try parseStringPool(data: data, chunkOffset: offset, headerSize: headerSize, chunkSize: chunkSize)

            case resXMLResourceMapType:
                let bodyStart = offset + headerSize
                let bodyLength = chunkSize - headerSize
                let count = bodyLength / 4
                resourceIDs.reserveCapacity(count)
                for i in 0..<count {
                    resourceIDs.append(readUInt32(data, at: bodyStart + i * 4))
                }

            case resXMLStartElementType:
                // Start element header: 16 bytes (ResXMLTree_node), followed by ResXMLTree_attrExt (20 bytes).
                let extOffset = offset + headerSize
                guard extOffset + 20 <= offset + chunkSize else {
                    throw BinaryXMLError.truncatedData
                }
                let nameIndex = Int(readInt32(data, at: extOffset + 4))
                let attributeStart = Int(readUInt16(data, at: extOffset + 8))
                let attributeSize = Int(readUInt16(data, at: extOffset + 10))
                let attributeCount = Int(readUInt16(data, at: extOffset + 12))
                guard attributeSize >= 20 else { throw BinaryXMLError.truncatedData }

                let elementName = string(at: nameIndex, in: strings)
                let attrsBase = extOffset + attributeStart

                if elementName == "manifest" {
                    foundManifest = true
                    for i in 0..<attributeCount {
                        let attrOffset = attrsBase + i * attributeSize
                        guard attrOffset + 20 <= offset + chunkSize else { throw BinaryXMLError.truncatedData }
                        let attr = parseAttribute(data: data, at: attrOffset, strings: strings, resourceIDs: resourceIDs)

                        if attr.name == "package" {
                            packageName = attr.stringValue
                        } else if attr.resourceID == attrVersionCode || attr.name == "versionCode" {
                            versionCodeLow = attr.intValue
                        } else if attr.resourceID == attrVersionCodeMajor || attr.name == "versionCodeMajor" {
                            versionCodeMajor = attr.intValue
                        } else if attr.resourceID == attrVersionName || attr.name == "versionName" {
                            versionName = attr.stringValue
                        }
                    }
                } else if elementName == "uses-sdk" {
                    for i in 0..<attributeCount {
                        let attrOffset = attrsBase + i * attributeSize
                        guard attrOffset + 20 <= offset + chunkSize else { throw BinaryXMLError.truncatedData }
                        let attr = parseAttribute(data: data, at: attrOffset, strings: strings, resourceIDs: resourceIDs)

                        if attr.resourceID == attrMinSdkVersion || attr.name == "minSdkVersion" {
                            if let v = attr.intValue { minSdkVersion = Int(v) }
                        } else if attr.resourceID == attrTargetSdkVersion || attr.name == "targetSdkVersion" {
                            if let v = attr.intValue { targetSdkVersion = Int(v) }
                        } else if attr.resourceID == attrMaxSdkVersion || attr.name == "maxSdkVersion" {
                            if let v = attr.intValue { maxSdkVersion = Int(v) }
                        }
                    }
                }

            default:
                break
            }

            offset += chunkSize
        }

        guard foundManifest else { throw BinaryXMLError.missingManifestElement }
        guard let pkg = packageName, !pkg.isEmpty else { throw BinaryXMLError.missingPackageName }
        guard let low = versionCodeLow else { throw BinaryXMLError.missingVersionCode }

        let fullVersionCode: Int64
        if let major = versionCodeMajor, major != 0 {
            fullVersionCode = (Int64(major) << 32) | Int64(UInt32(bitPattern: low))
        } else {
            fullVersionCode = Int64(low)
        }

        return APKManifestInfo(
            packageName: pkg,
            versionCode: fullVersionCode,
            versionName: versionName,
            minSdkVersion: minSdkVersion,
            targetSdkVersion: targetSdkVersion,
            maxSdkVersion: maxSdkVersion
        )
    }

    private struct ParsedAttribute {
        let name: String?
        let resourceID: UInt32?
        let stringValue: String?
        let intValue: Int32?
    }

    private static func parseAttribute(
        data: Data,
        at offset: Int,
        strings: [String],
        resourceIDs: [UInt32]
    ) -> ParsedAttribute {
        let nameIdx = Int(readInt32(data, at: offset + 4))
        let rawValueIdx = Int(readInt32(data, at: offset + 8))
        let valueType = data[offset + 15]
        let valueData = readInt32(data, at: offset + 16)

        let name = string(at: nameIdx, in: strings)
        let resID: UInt32? = (nameIdx >= 0 && nameIdx < resourceIDs.count) ? resourceIDs[nameIdx] : nil

        var strVal: String?
        var intVal: Int32?

        if valueType == typeString {
            strVal = string(at: Int(valueData), in: strings) ?? string(at: rawValueIdx, in: strings)
        } else if valueType == typeIntDec || valueType == typeIntHex {
            intVal = valueData
            strVal = string(at: rawValueIdx, in: strings) ?? String(valueData)
        } else if rawValueIdx >= 0 {
            strVal = string(at: rawValueIdx, in: strings)
        }

        return ParsedAttribute(name: name, resourceID: resID, stringValue: strVal, intValue: intVal)
    }

    private static func parseStringPool(
        data: Data,
        chunkOffset: Int,
        headerSize: Int,
        chunkSize: Int
    ) throws -> [String] {
        guard headerSize >= 28, chunkOffset + 28 <= data.count else {
            throw BinaryXMLError.invalidStringPool
        }
        let stringCount = Int(readUInt32(data, at: chunkOffset + 8))
        let flags = readUInt32(data, at: chunkOffset + 16)
        let stringsStart = Int(readUInt32(data, at: chunkOffset + 20))
        let isUTF8 = (flags & 0x0000_0100) != 0

        let offsetsBase = chunkOffset + headerSize
        let stringsBase = chunkOffset + stringsStart
        let chunkEnd = chunkOffset + chunkSize
        guard offsetsBase + stringCount * 4 <= chunkEnd, stringsBase <= chunkEnd else {
            throw BinaryXMLError.invalidStringPool
        }

        var result: [String] = []
        result.reserveCapacity(stringCount)

        for i in 0..<stringCount {
            let relOffset = Int(readUInt32(data, at: offsetsBase + i * 4))
            var cursor = stringsBase + relOffset
            guard cursor < chunkEnd else { throw BinaryXMLError.invalidStringPool }

            if isUTF8 {
                // Skip UTF-16 character length (1 or 2 bytes)
                let (_, lenBytes1) = try readUTF8Length(data, at: cursor, limit: chunkEnd)
                cursor += lenBytes1
                // Read UTF-8 byte length (1 or 2 bytes)
                let (byteCount, lenBytes2) = try readUTF8Length(data, at: cursor, limit: chunkEnd)
                cursor += lenBytes2
                guard cursor + byteCount <= chunkEnd else { throw BinaryXMLError.invalidStringPool }
                let strData = data.subdata(in: cursor..<(cursor + byteCount))
                result.append(String(data: strData, encoding: .utf8) ?? "")
            } else {
                // UTF-16LE length (2 or 4 bytes)
                let (charCount, lenBytes) = try readUTF16Length(data, at: cursor, limit: chunkEnd)
                cursor += lenBytes
                let byteCount = charCount * 2
                guard cursor + byteCount <= chunkEnd else { throw BinaryXMLError.invalidStringPool }
                let strData = data.subdata(in: cursor..<(cursor + byteCount))
                result.append(String(data: strData, encoding: .utf16LittleEndian) ?? "")
            }
        }

        return result
    }

    private static func readUTF8Length(_ data: Data, at offset: Int, limit: Int) throws -> (Int, Int) {
        guard offset < limit else { throw BinaryXMLError.invalidStringPool }
        let first = Int(data[offset])
        if (first & 0x80) == 0 {
            return (first, 1)
        }
        guard offset + 1 < limit else { throw BinaryXMLError.invalidStringPool }
        let second = Int(data[offset + 1])
        return (((first & 0x7F) << 8) | second, 2)
    }

    private static func readUTF16Length(_ data: Data, at offset: Int, limit: Int) throws -> (Int, Int) {
        guard offset + 2 <= limit else { throw BinaryXMLError.invalidStringPool }
        let first = Int(readUInt16(data, at: offset))
        if (first & 0x8000) == 0 {
            return (first, 2)
        }
        guard offset + 4 <= limit else { throw BinaryXMLError.invalidStringPool }
        let second = Int(readUInt16(data, at: offset + 2))
        return (((first & 0x7FFF) << 16) | second, 4)
    }

    private static func string(at index: Int, in pool: [String]) -> String? {
        guard index >= 0, index < pool.count else { return nil }
        return pool[index]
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

    private static func readInt32(_ data: Data, at offset: Int) -> Int32 {
        Int32(bitPattern: readUInt32(data, at: offset))
    }
}
