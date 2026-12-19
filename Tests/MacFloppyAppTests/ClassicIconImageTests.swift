import AppKit
import XCTest
@testable import MacFloppyApp

final class ClassicIconImageTests: XCTestCase {
    private func mono(_ side: Int) -> Data {
        let plane = side * side / 8
        return Data(repeating: 0xf0, count: plane) + Data(repeating: 0, count: side / 8)
            + Data(repeating: 0xff, count: plane - side / 8)
    }

    private func family(_ chunks: [(String, Data)]) -> Data {
        func record(_ name: String, _ body: Data) -> Data {
            let length = UInt32(body.count + 8)
            return Data(name.utf8) + Data((0..<4).map { UInt8(truncatingIfNeeded: length >> (24 - $0 * 8)) }) + body
        }
        return record("icns", chunks.reduce(Data()) { $0 + record($1.0, $1.1) })
    }

    private func pixel(_ image: NSImage, _ x: Int, _ y: Int) throws -> [Int] {
        let side = Int(image.size.width)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.current?.flushGraphics()
        var values = [Int](repeating: 0, count: 4)
        bitmap.getPixel(&values, atX: x, y: y)
        return values
    }

    func testMonochromeIconsDrawInkPaperAndMask() throws {
        for (type, side) in [("ICN#", 32), ("ics#", 16)] {
            let image = try XCTUnwrap(ClassicIconImage.decode(family([(type, mono(side))])))
            XCTAssertEqual(image.size.width, CGFloat(side))
            XCTAssertEqual(try pixel(image, 0, 0), [0, 0, 0, 0], type)
            XCTAssertEqual(try pixel(image, 0, 1), [0, 0, 0, 255], type)
            XCTAssertEqual(try pixel(image, 4, 1), [255, 255, 255, 255], type)
        }
    }

    func testColorIconsUseSystemPalettesAndPreferEightBit() throws {
        let four = ("icl4", Data(repeating: 0x38, count: 512))
        let image4 = try XCTUnwrap(ClassicIconImage.decode(family([("ICN#", mono(32)), four])))
        XCTAssertEqual(try pixel(image4, 0, 1), [0xdd, 0x08, 0x06, 255])
        XCTAssertEqual(try pixel(image4, 1, 1), [0x1f, 0xb7, 0x14, 255])
        XCTAssertEqual(try pixel(image4, 0, 0), [0, 0, 0, 0])

        let expected: [(UInt8, [Int])] = [
            (0, [255, 255, 255, 255]), (5, [255, 255, 0, 255]), (35, [255, 0, 0, 255]), (210, [0, 0, 255, 255]),
            (215, [0xee, 0, 0, 255]), (225, [0, 0xee, 0, 255]), (235, [0, 0, 0xee, 255]),
            (245, [0xee, 0xee, 0xee, 255]), (254, [0x11, 0x11, 0x11, 255]), (255, [0, 0, 0, 255])
        ]
        for (index, color) in expected {
            let eight = ("icl8", Data(repeating: index, count: 1024))
            let image = try XCTUnwrap(ClassicIconImage.decode(family([("ICN#", mono(32)), four, eight])))
            XCTAssertEqual(try pixel(image, 0, 1), color, "palette index \(index)")
        }
    }

    func testSmallColorIconsAndCombinedRepresentations() throws {
        let small4 = family([("ics#", mono(16)), ("ics4", Data(repeating: 0x38, count: 128))])
        let small8 = family([("ics#", mono(16)), ("ics8", Data(repeating: 35, count: 256))])
        XCTAssertEqual(try pixel(XCTUnwrap(ClassicIconImage.decode(small4)), 0, 1), [0xdd, 0x08, 0x06, 255])
        XCTAssertEqual(try pixel(XCTUnwrap(ClassicIconImage.decode(small8)), 0, 1), [255, 0, 0, 255])

        let both = family([("ICN#", mono(32)), ("ics#", mono(16))])
        let image = try XCTUnwrap(ClassicIconImage.decode(both))
        XCTAssertEqual(image.representations.count, 2)
        XCTAssertEqual(image.size.width, 32)
    }

    func testMalformedOrInvisibleFamiliesAreRejected() {
        let valid = family([("ICN#", mono(32))])
        var invalidLength = valid
        invalidLength[7] = 0
        XCTAssertNil(ClassicIconImage.decode(Data()))
        XCTAssertNil(ClassicIconImage.decode(valid.dropLast()))
        XCTAssertNil(ClassicIconImage.decode(invalidLength))
        XCTAssertNil(ClassicIconImage.decode(family([("ICN#", mono(32)), ("ICN#", mono(32))])))
        XCTAssertNil(ClassicIconImage.decode(family([("ICN#", Data(repeating: 0xff, count: 255))])))
        XCTAssertNil(ClassicIconImage.decode(family([("ICN#", Data(repeating: 0xff, count: 128) + Data(count: 128))])))
        XCTAssertNil(ClassicIconImage.decode(family([("icl8", Data(repeating: 5, count: 1024))])))
    }
}
