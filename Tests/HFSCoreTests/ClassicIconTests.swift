import XCTest
import AppKit
@testable import HFSCore

final class ClassicIconTests: XCTestCase {
    func testBundleChoosesMappedApplicationAndDocumentIconsNotFirstResource() throws {
        let resources = bundledResources()
        let volume = try iconVolume(resources)
        let catalog = ClassicIconCatalog(volume: volume)
        XCTAssertTrue(catalog.diagnostics.isEmpty, "\(catalog.diagnostics)")
        let application = try XCTUnwrap(catalog.icons[16])
        let document = try XCTUnwrap(catalog.icons[18])
        XCTAssertEqual(application.subdata(in: 16..<272), bitmap(0xaa))
        XCTAssertEqual(document.subdata(in: 16..<272), bitmap(0x55))
        XCTAssertNotEqual(application, document)
        XCTAssertNil(catalog.icons[17])
        let entry = try XCTUnwrap(volume.entries.first { $0.id == 16 })
        XCTAssertEqual(entry.fileTypeName, "APPL")
        XCTAssertEqual(entry.creatorName, "DEMO")
        XCTAssertEqual(try volume.data(for: entry, fork: .resource), resources)
    }

    func testColorFamilyDecodesWithNativeMaskAndPalette() throws {
        let catalog = ClassicIconCatalog(volume: try iconVolume(bundledResources()))
        let data = try XCTUnwrap(catalog.icons[16])
        let image = try XCTUnwrap(NSImage(data: data))
        XCTAssertTrue(image.isValid)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: data))
        XCTAssertEqual(bitmap.pixelsWide, 32)
        XCTAssertEqual(bitmap.pixelsHigh, 32)
        XCTAssertTrue(bitmap.hasAlpha)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 0, y: 0)).alphaComponent, 0, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(bitmap.colorAt(x: 1, y: 0)).alphaComponent, 1, accuracy: 0.01)
    }

    func testSignedCustomIconIDOverridesBundle() throws {
        let resources = resourceFork([
            ("ICN#", -16455, bitmap(0xcc)),
            ("ICN#", 128, bitmap(0xaa))
        ])
        let volume = try iconVolume(resources, custom: true)
        let catalog = ClassicIconCatalog(volume: volume)
        XCTAssertTrue(catalog.diagnostics.isEmpty)
        XCTAssertEqual(try XCTUnwrap(catalog.icons[16]).subdata(in: 16..<272), bitmap(0xcc))
    }

    func testSmallAndLargeMonochromeCustomIconsDecodeNatively() throws {
        for (type, bytes, pixels) in [("ics#", 64, 16), ("ICN#", 256, 32)] {
            let resources = resourceFork([(type, -16455, Data(repeating: 0xff, count: bytes))])
            let catalog = ClassicIconCatalog(volume: try iconVolume(resources, custom: true))
            let data = try XCTUnwrap(catalog.icons[16])
            let image = try XCTUnwrap(NSImage(data: data), type)
            XCTAssertTrue(image.isValid, type)
            let bitmap = try XCTUnwrap(NSBitmapImageRep(data: XCTUnwrap(image.tiffRepresentation)), type)
            XCTAssertEqual(bitmap.pixelsWide, pixels)
            XCTAssertEqual(bitmap.pixelsHigh, pixels)
        }
    }

    func testUnsupportedCustomIconShowsDiagnosticRatherThanInvalidPreview() throws {
        let resources = resourceFork([("ich#", -16455, Data(repeating: 0xff, count: 576))])
        let catalog = ClassicIconCatalog(volume: try iconVolume(resources, custom: true))
        XCTAssertNil(catalog.icons[16])
        XCTAssertTrue(try XCTUnwrap(catalog.diagnostics[16]).contains("no supported"))
    }

    func testFolderCustomIconComesFromIconCarriageReturnChild() throws {
        let resources = resourceFork([("ICN#", -16455, bitmap(0xcc))])
        var image = Fixture.image(resourceData: resources)
        let folder = Fixture.directory(id: 17, parent: 2, name: "Folder")
        let original = Fixture.file(id: 16, parent: 2, name: "Read Me", bytes: 1600,
                                    blocks: [5, 7, 9], resource: true,
                                    resourceSize: resources.count, resourceStart: resources.count <= 512 ? 6 : 12)
        let iconFile = Fixture.key(parent: 17, name: "Icon\r") + original.dropFirst(Fixture.key(parent: 2, name: "Read Me").count)
        var records = folder + iconFile
        records.put16(0x0400, at: Fixture.key(parent: 2, name: "Folder").count + 22 + 8)
        let split = folder.count
        let first = [Fixture.directory(id: 2, parent: 1, name: "Test Disk"),
                     Fixture.thread(id: 2, parent: 1, name: "Test Disk")]
        image.replaceSubrange(3584..<4096, with: Fixture.leaf(first, previous: 0, next: 2))
        image.replaceSubrange(4096..<4608, with: Fixture.leaf([
            records.subdata(in: 0..<split), records.subdata(in: split..<records.count)
        ], previous: 1, next: 0))
        image.put32(4, at: 3072 + 20)
        let catalog = ClassicIconCatalog(volume: try HFSVolume(data: image))
        XCTAssertTrue(catalog.diagnostics.isEmpty, "\(catalog.diagnostics)")
        XCTAssertEqual(try XCTUnwrap(catalog.icons[17]).subdata(in: 16..<272), bitmap(0xcc))
    }

    func testNoArbitraryIconWhenNoBundleOrCustomFlag() throws {
        let catalog = ClassicIconCatalog(volume: try iconVolume(resourceFork([("ICN#", 128, bitmap(0xaa))])))
        XCTAssertTrue(catalog.icons.isEmpty)
        XCTAssertTrue(catalog.diagnostics.isEmpty)
    }

    func testMalformedMapsAndDuplicateIDsAreRejected() throws {
        let good = resourceFork([("ICN#", 128, bitmap(0xaa))])
        var length = good
        length.put32(UInt32.max, at: 8)
        XCTAssertThrowsError(try ClassicResourceFork(data: length))
        var reference = good
        let map = Int(try Binary(bytes: good).u32(4))
        reference.put32(0x00ff_ffff, at: map + 38 + 4)
        XCTAssertThrowsError(try ClassicResourceFork(data: reference))
        var truncated = good
        truncated.removeLast()
        XCTAssertThrowsError(try ClassicResourceFork(data: truncated))
        XCTAssertThrowsError(try ClassicResourceFork(data: resourceFork([
            ("ICN#", 128, bitmap(0xaa)), ("ICN#", 128, bitmap(0x55))
        ])))
        var overlapping = resourceFork([("ICN#", 128, bitmap(0xaa)), ("FREF", 100, Data([0]))])
        let mapStart = Int(try Binary(bytes: overlapping).u32(4))
        overlapping.put16(18, at: mapStart + 44)
        XCTAssertThrowsError(try ClassicResourceFork(data: overlapping))
        let volume = try iconVolume(length)
        let catalog = ClassicIconCatalog(volume: volume)
        XCTAssertTrue(catalog.icons.isEmpty)
        XCTAssertNotNil(catalog.diagnostics[16])
        XCTAssertEqual(try volume.data(for: XCTUnwrap(volume.entries.first { $0.id == 16 }), fork: .resource), length)
    }

    func testMalformedBundleAndIncorrectPixelLengthProduceDiagnostics() throws {
        var resources = bundledResources()
        let fork = try ClassicResourceFork(data: resources)
        XCTAssertNotNil(fork.resource(type: 0x424e444c, id: 128))
        resources = resourceFork([("BNDL", 128, Data("short".utf8))])
        XCTAssertNotNil(ClassicIconCatalog(volume: try iconVolume(resources)).diagnostics[16])
        let invalidPixels = bundledResources(icon: Data(repeating: 0, count: 255))
        XCTAssertNotNil(ClassicIconCatalog(volume: try iconVolume(invalidPixels)).diagnostics[16])
    }

    func testConflictingBundlesWithSameCreatorAreAmbiguousForDocuments() throws {
        let secondBundle = bundle(icon: 7)
        let ambiguous = resourceFork(resourceItems() + [("BNDL", 129, secondBundle)])
        let catalog = ClassicIconCatalog(volume: try iconVolume(ambiguous))
        XCTAssertNil(catalog.icons[18])
        XCTAssertTrue(try XCTUnwrap(catalog.diagnostics[18]).contains("Multiple"))
    }

    func testUserProvidedIconBearingImageWhenExplicitlyEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_ICON_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_ICON_SAMPLE to a read-only icon-bearing HFS/DC42 sample.")
        }
        let volume = try HFSVolume(data: Data(contentsOf: URL(fileURLWithPath: path)))
        let catalog = ClassicIconCatalog(volume: volume)
        XCTAssertFalse(catalog.icons.isEmpty, "No associated icons recovered: \(catalog.diagnostics)")
        for (id, data) in catalog.icons {
            XCTAssertTrue(try XCTUnwrap(NSImage(data: data), "Catalog ID \(id)").isValid)
        }
        print("Recovered \(catalog.icons.count) original icons; warnings: \(catalog.diagnostics)")
    }

    private func iconVolume(_ resources: Data, custom: Bool = false) throws -> HFSVolume {
        var image = Fixture.image(resourceData: resources)
        let fileBody = 3584 + 14 + Fixture.directory(id: 2, parent: 1, name: "Test Disk").count
            + Fixture.thread(id: 2, parent: 1, name: "Test Disk").count + Fixture.key(parent: 2, name: "Read Me").count
        image.replaceSubrange((fileBody + 4)..<(fileBody + 12), with: Data("APPLDEMO".utf8))
        if custom { image.put16(0x0400, at: fileBody + 12) }
        let documentBody = 4096 + 14 + Fixture.directory(id: 17, parent: 2, name: "Folder").count
            + Fixture.key(parent: 17, name: "Caf\u{00e9}/Test").count
        image.replaceSubrange((documentBody + 4)..<(documentBody + 12), with: Data("TEXTDEMO".utf8))
        return try HFSVolume(data: image)
    }

    private func bitmap(_ pattern: UInt8) -> Data {
        var mask = Data(repeating: 0xff, count: 128)
        mask[0] = 0x7f
        return Data(repeating: pattern, count: 128) + mask
    }

    private func bundle(icon: Int16 = 128) -> Data {
        var data = Data("DEMO".utf8) + Data(repeating: 0, count: 4)
        data.put16(1, at: 6)
        for (type, pairs) in [("ICN#", [(Int16(0), icon), (Int16(1), icon == 128 ? Int16(129) : icon)]),
                              ("FREF", [(Int16(0), Int16(100)), (Int16(1), Int16(101))])] {
            var mapping = Data(type.utf8) + Data(repeating: 0, count: 2 + pairs.count * 4)
            mapping.put16(UInt16(pairs.count - 1), at: 4)
            for (index, pair) in pairs.enumerated() {
                mapping.put16(UInt16(bitPattern: pair.0), at: 6 + index * 4)
                mapping.put16(UInt16(bitPattern: pair.1), at: 8 + index * 4)
            }
            data.append(mapping)
        }
        return data
    }

    private func resourceItems(icon: Data? = nil) -> [(String, Int16, Data)] {
        [("BNDL", 128, bundle()),
         ("FREF", 100, Data("APPL".utf8) + Data([0, 0, 0])),
         ("FREF", 101, Data("TEXT".utf8) + Data([0, 1, 0])),
         ("ICN#", 7, bitmap(0xf0)),
         ("ICN#", 128, icon ?? bitmap(0xaa)),
         ("ICN#", 129, bitmap(0x55)),
         ("icl4", 128, Data(repeating: 0x12, count: 512))]
    }

    private func bundledResources(icon: Data? = nil) -> Data { resourceFork(resourceItems(icon: icon)) }

    private func resourceFork(_ items: [(String, Int16, Data)]) -> Data {
        var payloads = Data()
        var offsets: [Int] = []
        for item in items {
            offsets.append(payloads.count)
            var length = Data(repeating: 0, count: 4)
            length.put32(UInt32(item.2.count), at: 0)
            payloads.append(length)
            payloads.append(item.2)
        }
        let types = Set(items.map(\.0)).sorted()
        var map = Data(repeating: 0, count: 30 + types.count * 8 + items.count * 12)
        map.put16(28, at: 24)
        map.put16(UInt16(map.count), at: 26)
        map.put16(UInt16(types.count - 1), at: 28)
        var reference = 30 + types.count * 8
        for (index, type) in types.enumerated() {
            let records = items.enumerated().filter { $0.element.0 == type }
            let record = 30 + index * 8
            map.replaceSubrange(record..<(record + 4), with: Data(type.utf8))
            map.put16(UInt16(records.count - 1), at: record + 4)
            map.put16(UInt16(reference - 28), at: record + 6)
            for (index, item) in records {
                map.put16(UInt16(bitPattern: item.1), at: reference)
                map.put16(0xffff, at: reference + 2)
                map.put32(UInt32(offsets[index]), at: reference + 4)
                reference += 12
            }
        }
        var header = Data(repeating: 0, count: 256)
        header.put32(256, at: 0)
        header.put32(UInt32(256 + payloads.count), at: 4)
        header.put32(UInt32(payloads.count), at: 8)
        header.put32(UInt32(map.count), at: 12)
        map.replaceSubrange(0..<16, with: header.prefix(16))
        return header + payloads + map
    }
}
