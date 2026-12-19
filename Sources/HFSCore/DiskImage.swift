import Foundation

public enum HFSImageFormat: String, Sendable {
    case raw = "Raw sectors"
    case diskCopy42 = "Disk Copy 4.2"
}

public struct DiskImageInspection: Sendable {
    public let format: HFSImageFormat
    public let hasData: Bool
    public let hasMacintoshSignature: Bool

    public init(data: Data) throws {
        let image = try DiskImage(data: data)
        guard image.sectors.count >= 2048, image.sectors.count <= HFSVolume.maximumImageSize else {
            throw HFSError.unsupported("sector data must be between 2 KiB and 32 MiB")
        }
        let signature = try Binary(bytes: image.sectors).u16(1024)
        format = image.format
        hasData = image.sectors.contains { $0 != 0 }
        hasMacintoshSignature = signature == 0x4244 || signature == 0xd2d7
    }
}

struct DiskImage: Sendable {
    let format: HFSImageFormat
    let sectors: Data
    private let header: Data
    let tags: Data
    private let padding: Data

    var supportsForkReplacement: Bool { tags.isEmpty }

    init(data: Data) throws {
        let reader = Binary(bytes: data)
        // A raw HFS boot block can contain arbitrary bytes, including DC42's short magic.
        if data.count >= 2048, data.count % 512 == 0,
           try reader.u16(1024) == 0x4244 || reader.u16(1024) == 0xd2d7 {
            format = .raw
            sectors = data
            header = Data()
            tags = Data()
            padding = Data()
            return
        }
        if data.count >= 84, try reader.u8(0) <= 63, try reader.u16(82) == 0x0100 {
            let size = Int(try reader.u32(64))
            let tagSize = Int(try reader.u32(68))
            let encoding = Int(try reader.u8(80))
            let diskFormat = try reader.u8(81)
            let capacities = [409_600, 819_200, 737_280, 1_474_560]
            let twiggy = encoding == 0x54 && size == 871_424 && diskFormat == 1
            guard twiggy || (capacities.indices.contains(encoding) && size == capacities[encoding]) else {
                throw HFSError.invalid("Disk Copy 4.2 disk encoding and data size disagree")
            }
            let expected = 84 + size + tagSize
            guard (twiggy ? tagSize == size / 512 * 12 : (tagSize == 0 || tagSize == size / 512 * 12)),
                  data.count >= expected else {
                throw HFSError.invalid("Disk Copy 4.2 data/tag lengths do not match the file (\(data.count) bytes)")
            }
            let padding = data.count - expected
            guard padding == 0 || (twiggy && padding <= 1023 && data.suffix(padding).allSatisfy({ $0 == 0x1a })) else {
                throw HFSError.invalid("Disk Copy 4.2 image has unexpected trailing data")
            }
            let sectors = try reader.data(84, size)
            let tags = try reader.data(84 + size, tagSize)
            guard Self.checksum(sectors) == (try reader.u32(72)) else {
                throw HFSError.invalid("Disk Copy 4.2 data checksum mismatch; image may be damaged")
            }
            // DC42 excludes the first sector's 12 tag bytes from its tag checksum.
            guard Self.checksum(Data(tags.dropFirst(12))) == (try reader.u32(76)) else {
                throw HFSError.invalid("Disk Copy 4.2 tag checksum mismatch; image may be damaged")
            }
            format = .diskCopy42
            self.sectors = sectors
            header = try reader.data(0, 84)
            self.tags = tags
            self.padding = Data(data.suffix(padding))
            return
        }
        if data.starts(with: [0x1f, 0x8b]) || data.starts(with: [0x50, 0x4b, 0x03, 0x04]) {
            throw HFSError.unsupported("compressed archive; decompress it first, then open the raw or Disk Copy 4.2 image")
        }
        if data.count >= 512, data.suffix(512).starts(with: Data("koly".utf8)) {
            throw HFSError.unsupported("UDIF/DMG container; convert it to raw sectors or Disk Copy 4.2 first")
        }
        guard data.count % 512 == 0 else {
            throw HFSError.unsupported("unrecognized image container (\(data.count) bytes). Open raw sector data or an uncompressed Disk Copy 4.2 image; the filename extension alone does not identify its format")
        }
        format = .raw
        sectors = data
        header = Data()
        tags = Data()
        padding = Data()
    }

    func replacingSectors(with replacement: Data) throws -> Data {
        guard replacement.count == sectors.count else {
            throw HFSError.invalid("replacement image changed sector-data length")
        }
        guard supportsForkReplacement else {
            throw HFSError.unsupported("Disk Copy 4.2 images with sector tags are read-only; edits could invalidate tag metadata")
        }
        if format == .raw { return replacement }
        var result = header
        result.put32(Self.checksum(replacement), at: 72)
        result.append(replacement)
        return result
    }

    func replacingTaggedSectors(with replacement: Data, tags replacementTags: Data) throws -> Data {
        guard format == .diskCopy42, !tags.isEmpty else {
            throw HFSError.unsupported("tagged sector replacement requires a tagged Disk Copy 4.2 image")
        }
        guard replacement.count == sectors.count, replacementTags.count == tags.count else {
            throw HFSError.invalid("replacement image changed sector-data or tag length")
        }
        var result = header
        result.put32(Self.checksum(replacement), at: 72)
        result.put32(Self.checksum(Data(replacementTags.dropFirst(12))), at: 76)
        result.append(replacement)
        result.append(replacementTags)
        result.append(padding)
        return result
    }

    static func checksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        for offset in stride(from: 0, to: data.count, by: 2) {
            sum = sum &+ (UInt32(data[offset]) << 8 | UInt32(data[offset + 1]))
            sum = (sum >> 1) | (sum << 31)
        }
        return sum
    }
}
