import Foundation

struct HFSName {
    let bytes: Data
    let value: String
    var sortKey: [UInt32] { Self.sortKey(bytes) }

    init(_ value: String) throws {
        let normalized = value.precomposedStringWithCanonicalMapping
        guard !normalized.isEmpty, !normalized.contains(":"), !normalized.contains("\0"),
              let bytes = normalized.data(using: .macOSRoman), bytes.count <= 31 else {
            throw HFSError.unsupported("name must be 1-31 Mac Roman bytes, with no colon or NUL: \(value)")
        }
        self.bytes = bytes
        self.value = normalized
    }

    static func sortKey(_ bytes: Data) -> [UInt32] {
        bytes.map { byte in
            let value = Int(byte)
            if value == 0x60 { return 0x4180 }
            if (0x61...0x7a).contains(value) { return UInt32(value - 0x20) << 8 }
            if (0x80...0xd8).contains(value) { return specialWeights[value - 0x80] }
            return UInt32(value) << 8
        }
    }

    // Protocol weights from Apple's UCStringCompareData.h, gCompareTable.
    // Copyright (c) 2000-2002, 2005 Apple Inc. The reference is published under APSL 2.0.
    // Reference: apple-oss-distributions/hfs, d1bac2f062e6e9c0dfcce302d9aacb10173d0eea.
    // These are classic-HFS byte ordering values, not Unicode or localized sorting.
    private static let specialWeights: [UInt32] = [
        0x4108, 0x410c, 0x4310, 0x4502, 0x4e0a, 0x4f08, 0x5508, 0x4182,
        0x4104, 0x4186, 0x4108, 0x410a, 0x410c, 0x4310, 0x4502, 0x4584,
        0x4586, 0x4588, 0x4982, 0x4984, 0x4986, 0x4988, 0x4e0a, 0x4f82,
        0x4f84, 0x4f86, 0x4f08, 0x4f0a, 0x5582, 0x5584, 0x5586, 0x5508,
        0xa000, 0xa100, 0xa200, 0xa300, 0xa400, 0xa500, 0xa600, 0x5382,
        0xa800, 0xa900, 0xaa00, 0xab00, 0xac00, 0xad00, 0x4114, 0x4f0e,
        0xb000, 0xb100, 0xb200, 0xb300, 0xb400, 0xb500, 0xb600, 0xb700,
        0xb800, 0xb900, 0xba00, 0x4192, 0x4f92, 0xbd00, 0x4114, 0x4f0e,
        0xc000, 0xc100, 0xc200, 0xc300, 0xc400, 0xc500, 0xc600, 0x2206,
        0x2208, 0xc900, 0x2000, 0x4104, 0x410a, 0x4f0a, 0x4f14, 0x4f14,
        0xd000, 0xd100, 0x2202, 0x2204, 0x2702, 0x2704, 0xd600, 0xd700,
        0x5988
    ]
}

extension Data {
    mutating func put16(_ value: UInt16, at offset: Int) {
        self[offset] = UInt8(truncatingIfNeeded: value >> 8)
        self[offset + 1] = UInt8(truncatingIfNeeded: value)
    }
}
