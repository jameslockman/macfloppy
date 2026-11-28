import Foundation

enum Fixture {
    static let dataFork = Data((0..<1600).map { UInt8($0 % 251) })
    static let resourceFork = Data("RESOURCE".utf8)
    static let finderInfo = Data("TEXTttxt".utf8) + Data(repeating: 0, count: 24)

    static func mfsImage() -> Data {
        var image = Data(repeating: 0, count: 409_600)
        image.put16(0xd2d7, at: 1024)
        image.put32(3_800_000_000, at: 1026)
        image.put32(3_800_000_001, at: 1030)
        image.put16(1, at: 1036)
        image.put16(4, at: 1038)
        image.put16(12, at: 1040)
        image.put16(391, at: 1042)
        image.put32(1024, at: 1044)
        image.put16(16, at: 1052)
        image.put32(3, at: 1054)
        image.put16(388, at: 1058)
        image.putName("MFS Test", at: 1060)
        // Packed 12-bit links: block 2 -> 4 -> end, block 3 -> end.
        image.replaceSubrange(1088..<1093, with: [0x00, 0x40, 0x01, 0x00, 0x10])
        let entry = 2048
        image[entry] = 0x81
        image.replaceSubrange((entry + 2)..<(entry + 18), with: finderInfo.prefix(16))
        image.put32(2, at: entry + 18)
        image.put16(2, at: entry + 22)
        image.put32(UInt32(dataFork.count), at: entry + 24)
        image.put32(2048, at: entry + 28)
        image.put16(3, at: entry + 32)
        image.put32(UInt32(resourceFork.count), at: entry + 34)
        image.put32(1024, at: entry + 38)
        image.put32(3_800_000_000, at: entry + 42)
        image.put32(3_800_000_001, at: entry + 46)
        image.putName("MFS/File", at: entry + 50)
        image.replaceSubrange(8192..<9216, with: dataFork.prefix(1024))
        image.replaceSubrange(10240..<(10240 + dataFork.count - 1024), with: dataFork.dropFirst(1024))
        image.replaceSubrange(9216..<(9216 + resourceFork.count), with: resourceFork)
        return image
    }

    static func diskCopyImage(sectors: Data? = nil, withTags: Bool = false) -> Data {
        let sectors = sectors ?? image()
        var header = Data(repeating: 0, count: 84)
        header.putName("Test Disk", at: 0)
        // Bytes after the Pascal name need not be zero in real Disk Copy images.
        header[63] = 0xff
        header.put32(UInt32(sectors.count), at: 64)
        let tags = withTags ? Data(repeating: 0x5a, count: sectors.count / 512 * 12) : Data()
        header.put32(UInt32(tags.count), at: 68)
        header.put32(diskCopyChecksum(sectors), at: 72)
        header.put32(diskCopyChecksum(Data(tags.dropFirst(12))), at: 76)
        switch sectors.count {
        case 409_600: header[80] = 0; header[81] = 0x02
        case 819_200: header[80] = 1; header[81] = 0x22
        case 737_280: header[80] = 2; header[81] = 0x22
        default: header[80] = 3; header[81] = 0x22
        }
        header.put16(0x0100, at: 82)
        return header + sectors + tags
    }

    static func diskCopyChecksum(_ data: Data) -> UInt32 {
        var checksum: UInt32 = 0
        for offset in stride(from: 0, to: data.count, by: 2) {
            let word = UInt32(data[offset]) * 256 + UInt32(data[offset + 1])
            checksum = checksum &+ word
            checksum = (checksum >> 1) | (checksum << 31)
        }
        return checksum
    }

    static func image(resourceData: Data? = nil) -> Data {
        let resource = resourceData ?? resourceFork
        let resourceStart = resource.count <= 512 ? 6 : 12
        let resourceBlocks = (resource.count + 511) / 512
        var image = Data(repeating: 0, count: 1_474_560)
        image.put16(0x4244, at: 1024)
        image.put32(3_800_000_000, at: 1026)
        image.put32(3_800_000_000, at: 1030)
        image.put16(0x0100, at: 1034)
        image.put16(3, at: 1038)
        image.put16(2874, at: 1042)
        image.put32(512, at: 1044)
        image.put16(4, at: 1052)
        image.put32(32, at: 1054)
        let allocatedBlocks = Set([0, 1, 2, 3, 4, 5, 7, 8, 9, 11] +
                                  Array(resourceStart..<(resourceStart + resourceBlocks)))
        image.put16(UInt16(2874 - allocatedBlocks.count), at: 1058)
        image.putName("Test Disk", at: 1060)
        image.put32(1, at: 1094)
        image.put32(1024, at: 1154)
        image.putExtent(start: 0, count: 2, at: 1158)
        image.put32(1536, at: 1170)
        image.putExtent(start: 2, count: 3, at: 1174)
        for block in allocatedBlocks {
            image[1536 + block / 8] |= 0x80 >> (block % 8)
        }
        let extentRecord: Data = {
            var data = Data(repeating: 0, count: 20)
            data[0] = 7
            data.put32(16, at: 2)
            data.put16(3, at: 6)
            data.putExtent(start: 11, count: 1, at: 8)
            return data
        }()
        image.replaceSubrange(2048..<2560, with: header(nodes: 2, records: 1, last: 1))
        image.replaceSubrange(2560..<3072, with: leaf([extentRecord], previous: 0, next: 0))
        image.replaceSubrange(3072..<3584, with: header(nodes: 3, records: 5, last: 2))
        let first = [directory(id: 2, parent: 1, name: "Test Disk"),
                     thread(id: 2, parent: 1, name: "Test Disk"),
                     file(id: 16, parent: 2, name: "Read Me", bytes: 1600, blocks: [5, 7, 9], resource: true,
                          resourceSize: resource.count, resourceStart: resourceStart)]
        let second = [directory(id: 17, parent: 2, name: "Folder"),
                      file(id: 18, parent: 17, name: "Caf\u{00e9}/Test", bytes: 2, blocks: [8], resource: false)]
        image.replaceSubrange(3584..<4096, with: leaf(first, previous: 0, next: 2))
        image.replaceSubrange(4096..<4608, with: leaf(second, previous: 1, next: 0))
        var consumed = 0
        for block in [5, 7, 9, 11] {
            let count = min(512, dataFork.count - consumed)
            let offset = 2048 + block * 512
            image.replaceSubrange(offset..<(offset + count), with: dataFork[consumed..<(consumed + count)])
            consumed += count
        }
        let resourceOffset = 2048 + resourceStart * 512
        image.replaceSubrange(resourceOffset..<(resourceOffset + resource.count), with: resource)
        image.replaceSubrange(6144..<6146, with: Data("OK".utf8))
        image.replaceSubrange((image.count - 1024)..<(image.count - 512), with: image[1024..<1536])
        return image
    }

    static func header(nodes: Int, records: Int, last: Int) -> Data {
        var data = Data(repeating: 0, count: 512)
        data[8] = 1
        data.put16(3, at: 10)
        data.put16(1, at: 14)
        data.put32(1, at: 16)
        data.put32(UInt32(records), at: 20)
        data.put32(1, at: 24)
        data.put32(UInt32(last), at: 28)
        data.put16(512, at: 32)
        data.put16(37, at: 34)
        data.put32(UInt32(nodes), at: 36)
        data.put16(14, at: 510)
        data.put16(120, at: 508)
        data.put16(248, at: 506)
        data.put16(504, at: 504)
        data[248] = 0xe0
        return data
    }

    static func leaf(_ records: [Data], previous: Int, next: Int) -> Data {
        var data = Data(repeating: 0, count: 512)
        data.put32(UInt32(next), at: 0)
        data.put32(UInt32(previous), at: 4)
        data[8] = 255
        data[9] = 1
        data.put16(UInt16(records.count), at: 10)
        var offset = 14
        for (index, record) in records.enumerated() {
            data.put16(UInt16(offset), at: 510 - index * 2)
            data.replaceSubrange(offset..<(offset + record.count), with: record)
            offset += record.count
        }
        precondition(offset <= 512 - (records.count + 1) * 2)
        data.put16(UInt16(offset), at: 510 - records.count * 2)
        return data
    }

    static func key(parent: UInt32, name: String) -> Data {
        let bytes = name.data(using: .macOSRoman)!
        var data = Data(repeating: 0, count: (8 + bytes.count) & ~1)
        data[0] = UInt8(6 + bytes.count)
        data.put32(parent, at: 2)
        data.putName(name, at: 6)
        return data
    }

    static func directory(id: UInt32, parent: UInt32, name: String) -> Data {
        var body = Data(repeating: 0, count: 70)
        body[0] = 1
        body.put32(id, at: 6)
        body.put32(3_800_000_000, at: 10)
        body.put32(3_800_000_001, at: 14)
        return key(parent: parent, name: name) + body
    }

    static func thread(id: UInt32, parent: UInt32, name: String) -> Data {
        var body = Data(repeating: 0, count: 46)
        body[0] = 3
        body.put32(parent, at: 10)
        body.putName(name, at: 14)
        return key(parent: id, name: "") + body
    }

    static func file(id: UInt32, parent: UInt32, name: String, bytes: Int, blocks: [Int], resource: Bool,
                     resourceSize: Int = 8, resourceStart: Int = 6) -> Data {
        var body = Data(repeating: 0, count: 102)
        body[0] = 2
        body[2] = 0x80
        body.replaceSubrange(4..<20, with: finderInfo.prefix(16))
        body.put32(id, at: 20)
        body.put16(UInt16(blocks[0]), at: 24)
        body.put32(UInt32(bytes), at: 26)
        body.put32(UInt32((bytes + 511) / 512 * 512), at: 30)
        body.put32(3_800_000_000, at: 44)
        body.put32(3_800_000_001, at: 48)
        for (index, block) in blocks.enumerated() { body.putExtent(start: block, count: 1, at: 74 + index * 4) }
        if resource {
            let count = (resourceSize + 511) / 512
            body.put16(UInt16(resourceStart), at: 34)
            body.put32(UInt32(resourceSize), at: 36)
            body.put32(UInt32(count * 512), at: 40)
            body.putExtent(start: resourceStart, count: count, at: 86)
        }
        return key(parent: parent, name: name) + body
    }
}

extension Data {
    mutating func put16(_ value: UInt16, at offset: Int) {
        self[offset] = UInt8(truncatingIfNeeded: value >> 8)
        self[offset + 1] = UInt8(truncatingIfNeeded: value)
    }
    mutating func put32(_ value: UInt32, at offset: Int) {
        for index in 0..<4 { self[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - index * 8)) }
    }
    mutating func putName(_ name: String, at offset: Int) {
        let bytes = name.data(using: .macOSRoman)!
        self[offset] = UInt8(bytes.count)
        replaceSubrange((offset + 1)..<(offset + 1 + bytes.count), with: bytes)
    }
    mutating func putExtent(start: Int, count: Int, at offset: Int) {
        put16(UInt16(start), at: offset)
        put16(UInt16(count), at: offset + 2)
    }
}
