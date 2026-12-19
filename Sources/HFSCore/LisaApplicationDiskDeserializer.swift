import Foundation

public struct LisaDeserializationReport: Equatable, Sendable {
    public let toolRecordsCleared: Int
    public let diskSerialCleared: Bool

    var hasChanges: Bool {
        toolRecordsCleared > 0 || diskSerialCleared
    }
}

public struct LisaDeserializationResult: Equatable, Sendable {
    public let image: Data
    public let report: LisaDeserializationReport
}

public enum LisaApplicationDiskDeserializer {
    private struct Scan {
        let image: DiskImage
        let toolRecordOffsets: [Int]
        let recognizedToolCount: Int
        let diskSerialOffset: Int?
        let report: LisaDeserializationReport
    }

    public static func canDeserialize(_ data: Data) -> Bool {
        guard let scan = try? scan(data) else { return false }
        return scan.recognizedToolCount > 0 && scan.report.hasChanges
    }

    public static func deserialize(_ data: Data) throws -> LisaDeserializationResult {
        let scan = try scan(data)
        guard scan.recognizedToolCount > 0, scan.report.hasChanges else {
            throw LisaError.unsupported("no recognized Lisa serialization metadata was found")
        }

        var sectors = scan.image.sectors
        if scan.report.diskSerialCleared, let diskSerialOffset = scan.diskSerialOffset {
            sectors.replaceSubrange(diskSerialOffset..<(diskSerialOffset + 4),
                                    with: Data(repeating: 0, count: 4))
        }
        for offset in scan.toolRecordOffsets {
            sectors.replaceSubrange((offset + 0x42)..<(offset + 0x46), with: Data(repeating: 0, count: 4))
            sectors.replaceSubrange((offset + 0x48)..<(offset + 0x4a), with: Data(repeating: 0, count: 2))
        }

        let output = try scan.image.replacingTaggedSectors(with: sectors, tags: scan.image.tags)
        try validateDeserialized(output)
        return LisaDeserializationResult(image: output, report: scan.report)
    }

    public static func validateDeserialized(_ data: Data) throws {
        let scan = try scan(data)
        guard scan.recognizedToolCount > 0, !scan.report.hasChanges else {
            throw LisaError.invalid("Lisa serialization metadata remains after deserialization")
        }
    }

    private static func scan(_ data: Data) throws -> Scan {
        let image = try DiskImage(data: data)
        guard image.format == .diskCopy42, !image.tags.isEmpty else {
            throw LisaError.unsupported("serialization removal requires a tagged Disk Copy 4.2 image")
        }

        let sectorCount = image.sectors.count / 512
        guard sectorCount > 32 else {
            throw LisaError.invalid("Lisa image is too small to contain application records")
        }

        let sectors = Binary(bytes: image.sectors)
        let tags = Binary(bytes: image.tags)
        let masterOffset = 28 * 512
        let masterTagOffset = 28 * 12
        let fileSystemVersion = try sectors.u16(masterOffset)
        guard fileSystemVersion == 0x000f || fileSystemVersion == 0x0011 else {
            throw LisaError.unsupported("serialization removal supports Lisa OS 2 and 3 images only")
        }

        let masterLabel = Data("Office System".utf8)
        let hasMasterLabel = try tags.u8(masterTagOffset + 4) == 0
            && tags.u8(masterTagOffset + 5) == 1
            && sectors.data(masterOffset + 0x0d, masterLabel.count) == masterLabel
        let diskSerialOffset = hasMasterLabel ? masterOffset + 0xcc : nil
        let diskSerialCleared: Bool
        if let diskSerialOffset {
            diskSerialCleared = try sectors.u32(diskSerialOffset) != 0
        } else {
            diskSerialCleared = false
        }

        var toolRecordOffsets: [Int] = []
        var recognizedToolCount = 0
        for sector in 32..<sectorCount {
            let tagOffset = sector * 12
            guard try tags.u8(tagOffset + 4) == 0xff else { continue }
            let sectorOffset = sector * 512
            let nameLength = Int(try sectors.u8(sectorOffset))
            guard nameLength > 6, nameLength < 32,
                  isToolObjectName(try sectors.data(sectorOffset + 1, nameLength)) else {
                continue
            }
            recognizedToolCount += 1
            let serial = try sectors.u32(sectorOffset + 0x42)
            let flags = try sectors.u16(sectorOffset + 0x48)
            if serial != 0 || flags != 0 {
                toolRecordOffsets.append(sectorOffset)
            }
        }

        return Scan(
            image: image,
            toolRecordOffsets: toolRecordOffsets,
            recognizedToolCount: recognizedToolCount,
            diskSerialOffset: diskSerialOffset,
            report: LisaDeserializationReport(
                toolRecordsCleared: toolRecordOffsets.count,
                diskSerialCleared: diskSerialCleared
            )
        )
    }

    private static func isToolObjectName(_ data: Data) -> Bool {
        let bytes = Array(data)
        guard bytes.count > 6, bytes.count < 32,
              bytes[0] == 0x7b,
              bytes[1] == 0x54 || bytes[1] == 0x74,
              bytes[bytes.count - 4] == 0x7d,
              bytes[bytes.count - 3] == 0x4f || bytes[bytes.count - 3] == 0x6f,
              bytes[bytes.count - 2] == 0x42 || bytes[bytes.count - 2] == 0x62,
              bytes[bytes.count - 1] == 0x4a || bytes[bytes.count - 1] == 0x6a else {
            return false
        }
        let toolNumber = bytes[2..<(bytes.count - 4)]
        return !toolNumber.isEmpty && toolNumber.allSatisfy { (0x30...0x39).contains($0) }
    }
}
