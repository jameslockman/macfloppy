import XCTest
@testable import HFSCore

final class LisaApplicationIconTests: XCTestCase {
    func testDecodesLisaFontStrikePictureAndMask() throws {
        let bitmap = try LisaApplicationIconDecoder.decode(iconFile())

        XCTAssertEqual(bitmap.width, 48)
        XCTAssertEqual(bitmap.height, 32)
        XCTAssertEqual(Array(bitmap.rgba.prefix(12)), [
            0, 0, 0, 255,
            255, 255, 255, 255,
            255, 255, 255, 0
        ])
    }

    func testRejectsTruncatedAndInvalidLisaIconFiles() throws {
        XCTAssertThrowsError(try LisaApplicationIconDecoder.decode(Data(repeating: 0, count: 813)))

        var invalidHeader = iconFile()
        invalidHeader[1] = 4
        XCTAssertThrowsError(try LisaApplicationIconDecoder.decode(invalidHeader))

        var invalidTables = iconFile()
        invalidTables[795] = 1
        XCTAssertThrowsError(try LisaApplicationIconDecoder.decode(invalidTables))
    }

    func testProvidedApplicationIconsDecodeWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_ICON_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_ICON_SAMPLES to the Lisa application disk folder.")
        }

        for name in ["label_list_for_7_7.dc42", "lisa_phone_book_for_7_7.dc42"] {
            let image = try Data(contentsOf: URL(fileURLWithPath: directory).appendingPathComponent(name))
            let volume = try LisaVolume(data: image)
            let desktop = try XCTUnwrap(LisaDesktopVolume(volume: volume))
            let applications = desktop.entries.filter { desktop.icons[$0.id] == .tool }
            let icons = try applications.compactMap { try desktop.applicationIconData(for: $0.id) }

            XCTAssertFalse(icons.isEmpty, "No Lisa application ICON file was associated in \(name).")
            for icon in icons {
                let bitmap = try LisaApplicationIconDecoder.decode(icon)
                XCTAssertEqual(bitmap.width, 48)
                XCTAssertEqual(bitmap.height, 32)
            }
        }
    }

    private func iconFile() -> Data {
        var data = Data(repeating: 0, count: 814)
        let header: [UInt16] = [3, 0, 2, 48, 0, 0xffe0, 48, 32, 394, 0, 32, 0, 12]
        for (index, value) in header.enumerated() {
            put16(value, at: index * 2, in: &data)
        }
        for (index, value) in [0, 48, 96, 144, 192].enumerated() {
            put16(UInt16(value), at: 794 + index * 2, in: &data)
        }
        for (index, value) in [48, 48, 48, 48, 0xffff].enumerated() {
            put16(UInt16(value), at: 804 + index * 2, in: &data)
        }

        setPixel(x: 0, y: 0, glyph: 1, in: &data)
        setPixel(x: 0, y: 0, glyph: 2, in: &data)
        setPixel(x: 1, y: 0, glyph: 2, in: &data)
        return data
    }

    private func put16(_ value: UInt16, at offset: Int, in data: inout Data) {
        data[offset] = UInt8(value >> 8)
        data[offset + 1] = UInt8(value & 0xff)
    }

    private func setPixel(x: Int, y: Int, glyph: Int, in data: inout Data) {
        let bit = glyph * 48 + x
        let offset = 26 + y * 24 + bit / 8
        data[offset] |= UInt8(0x80 >> (bit % 8))
    }
}
