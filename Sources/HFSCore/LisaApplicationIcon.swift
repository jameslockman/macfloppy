import Foundation

public struct LisaApplicationIconBitmap: Equatable, Sendable {
    public let width: Int
    public let height: Int
    public let rgba: Data
}

public enum LisaApplicationIconError: Error, Equatable {
    case unsupportedFormat
    case invalidHeader
    case invalidTables
}

public enum LisaApplicationIconDecoder {
    private static let width = 48
    private static let height = 32
    private static let rowBytes = 24
    private static let strikeOffset = 26
    private static let strikeBytes = rowBytes * height
    private static let locationTableOffset = strikeOffset + strikeBytes
    private static let offsetWidthTableOffset = locationTableOffset + 10
    private static let minimumSize = offsetWidthTableOffset + 10

    public static func decode(_ data: Data) throws -> LisaApplicationIconBitmap {
        guard data.count >= minimumSize, data.count <= 4096 else {
            throw LisaApplicationIconError.unsupportedFormat
        }

        let binary = Binary(bytes: data)
        let header: [UInt16] = try stride(from: 0, to: 26, by: 2).map { try binary.u16($0) }
        guard header == [3, 0, 2, 48, 0, 0xffe0, 48, 32, 394, 0, 32, 0, 12] else {
            throw LisaApplicationIconError.invalidHeader
        }

        let locations = try (0..<5).map { try binary.u16(locationTableOffset + $0 * 2) }
        let widths = try (0..<5).map { try binary.u16(offsetWidthTableOffset + $0 * 2) }
        guard locations == [0, 48, 96, 144, 192],
              widths == [48, 48, 48, 48, 0xffff] else {
            throw LisaApplicationIconError.invalidTables
        }

        var rgba = Data(repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let pixel = y * width + x
                let sourceOffset = strikeOffset + y * rowBytes
                let pictureBit = 48 + x
                let maskBit = 96 + x
                let isBlack = data[sourceOffset + pictureBit / 8] & (0x80 >> (pictureBit % 8)) != 0
                let isOpaque = data[sourceOffset + maskBit / 8] & (0x80 >> (maskBit % 8)) != 0
                let destination = pixel * 4
                let color: UInt8 = isBlack ? 0 : 255
                rgba[destination] = color
                rgba[destination + 1] = color
                rgba[destination + 2] = color
                rgba[destination + 3] = isOpaque ? 255 : 0
            }
        }

        return LisaApplicationIconBitmap(width: width, height: height, rgba: rgba)
    }
}
