import AppKit

enum ClassicIconImage {
    static func isFamily(_ data: Data) -> Bool { data.starts(with: Data("icns".utf8)) }

    static func decode(_ data: Data) -> NSImage? {
        guard isFamily(data), let chunks = chunks([UInt8](data)) else { return nil }
        let representations = [
            representation(side: 32, mono: chunks["ICN#"], four: chunks["icl4"], eight: chunks["icl8"]),
            representation(side: 16, mono: chunks["ics#"], four: chunks["ics4"], eight: chunks["ics8"])
        ].compactMap { $0 }
        guard let largest = representations.first else { return nil }
        let image = NSImage(size: largest.size)
        representations.forEach(image.addRepresentation)
        return image
    }

    private static func chunks(_ bytes: [UInt8]) -> [String: [UInt8]]? {
        guard bytes.count >= 8 else { return nil }
        let familyLength = bytes[4..<8].reduce(0) { $0 << 8 | Int($1) }
        guard familyLength == bytes.count else { return nil }
        var result: [String: [UInt8]] = [:]
        var cursor = 8
        while cursor < bytes.count {
            guard bytes.count - cursor >= 8 else { return nil }
            let length = bytes[(cursor + 4)..<(cursor + 8)].reduce(0) { $0 << 8 | Int($1) }
            guard length >= 8, length <= bytes.count - cursor else { return nil }
            let name = String(decoding: bytes[cursor..<(cursor + 4)], as: UTF8.self)
            guard result[name] == nil else { return nil }
            result[name] = Array(bytes[(cursor + 8)..<(cursor + length)])
            cursor += length
        }
        return result
    }

    private static func representation(side: Int, mono: [UInt8]?, four: [UInt8]?, eight: [UInt8]?) -> NSBitmapImageRep? {
        let pixels = side * side
        let plane = pixels / 8
        guard let mono, mono.count == plane * 2,
              four == nil || four?.count == pixels / 2,
              eight == nil || eight?.count == pixels,
              mono[plane...].contains(where: { $0 != 0 }),
              let bitmap = NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: side * 4, bitsPerPixel: 32),
              let output = bitmap.bitmapData else { return nil }
        for index in 0..<pixels {
            let bit = UInt8(0x80) >> UInt8(index % 8)
            let visible = mono[plane + index / 8] & bit != 0
            let color: UInt32
            if let eight {
                color = palette8[Int(eight[index])]
            } else if let four {
                color = palette4[Int(index % 2 == 0 ? four[index / 2] >> 4 : four[index / 2] & 15)]
            } else {
                color = mono[index / 8] & bit != 0 ? 0x000000 : 0xffffff
            }
            output[index * 4] = visible ? UInt8(color >> 16 & 255) : 0
            output[index * 4 + 1] = visible ? UInt8(color >> 8 & 255) : 0
            output[index * 4 + 2] = visible ? UInt8(color & 255) : 0
            output[index * 4 + 3] = visible ? 255 : 0
        }
        return bitmap
    }

    private static let palette4: [UInt32] = [
        0xffffff, 0xfcf305, 0xff6402, 0xdd0806, 0xf20884, 0x4600a5, 0x0000d4, 0x02abea,
        0x1fb714, 0x006411, 0x562c05, 0x90713a, 0xc0c0c0, 0x808080, 0x404040, 0x000000
    ]

    private static let palette8: [UInt32] = {
        let cube: [UInt32] = [0xff, 0xcc, 0x99, 0x66, 0x33, 0x00]
        let ramp: [UInt32] = [0xee, 0xdd, 0xbb, 0xaa, 0x88, 0x77, 0x55, 0x44, 0x22, 0x11]
        var colors: [UInt32] = []
        for red in cube { for green in cube { for blue in cube { colors.append(red << 16 | green << 8 | blue) } } }
        colors.removeLast()
        for scale: UInt32 in [0x010000, 0x000100, 0x000001, 0x010101] { colors += ramp.map { $0 * scale } }
        colors.append(0x000000)
        return colors
    }()
}
