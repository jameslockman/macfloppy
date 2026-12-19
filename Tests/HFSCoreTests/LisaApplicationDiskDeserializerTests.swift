import XCTest
@testable import HFSCore
import FloppyIO

final class LisaApplicationDiskDeserializerTests: XCTestCase {
    func testDeserializesRecognizedLisaOS2And3ToolRecords() throws {
        for version in [UInt16(0x000f), 0x0011] {
            let original = try serializedImage(version: version)
            let originalImage = try DiskImage(data: original)
            XCTAssertTrue(LisaApplicationDiskDeserializer.canDeserialize(original))

            let result = try LisaApplicationDiskDeserializer.deserialize(original)
            let updated = try DiskImage(data: result.image)

            XCTAssertEqual(result.report.toolRecordsCleared, 2)
            XCTAssertTrue(result.report.diskSerialCleared)
            XCTAssertEqual(updated.tags, originalImage.tags)
            XCTAssertEqual(updated.sectors.subdata(in: (28 * 512 + 0xcc)..<(28 * 512 + 0xd0)),
                           Data(repeating: 0, count: 4))
            for sector in [32, 33] {
                XCTAssertEqual(updated.sectors.subdata(in: (sector * 512 + 0x42)..<(sector * 512 + 0x46)),
                               Data(repeating: 0, count: 4))
                XCTAssertEqual(updated.sectors.subdata(in: (sector * 512 + 0x48)..<(sector * 512 + 0x4a)),
                               Data(repeating: 0, count: 2))
            }
            XCTAssertEqual(updated.sectors.subdata(in: (34 * 512)..<(35 * 512)),
                           originalImage.sectors.subdata(in: (34 * 512)..<(35 * 512)))
            XCTAssertEqual(updated.sectors.subdata(in: (35 * 512)..<(36 * 512)),
                           originalImage.sectors.subdata(in: (35 * 512)..<(36 * 512)))
            XCTAssertTrue(originalImage.sectors.subdata(in: (28 * 512 + 0xcc)..<(28 * 512 + 0xd0))
                .contains(where: { $0 != 0 }))
            XCTAssertFalse(LisaApplicationDiskDeserializer.canDeserialize(result.image))
            try LisaApplicationDiskDeserializer.validateDeserialized(result.image)
        }
    }

    func testRefusesUnknownLayoutsAndUnserializedImages() throws {
        let unknown = try serializedImage(version: 0x000f, diskSerial: 0,
                                          firstToolName: "{T13}data", secondToolName: "{T2}data")
        XCTAssertFalse(LisaApplicationDiskDeserializer.canDeserialize(unknown))
        XCTAssertThrowsError(try LisaApplicationDiskDeserializer.deserialize(unknown))

        let labelOnly = try serializedImage(version: 0x000f, firstToolName: "{T13}data",
                                            secondToolName: "{T2}data")
        XCTAssertFalse(LisaApplicationDiskDeserializer.canDeserialize(labelOnly))
        XCTAssertThrowsError(try LisaApplicationDiskDeserializer.deserialize(labelOnly))

        let unsupportedVersion = try serializedImage(version: 0x000e)
        XCTAssertFalse(LisaApplicationDiskDeserializer.canDeserialize(unsupportedVersion))
        XCTAssertThrowsError(try LisaApplicationDiskDeserializer.deserialize(unsupportedVersion))

        let raw = Data(repeating: 0, count: 4096)
        XCTAssertFalse(LisaApplicationDiskDeserializer.canDeserialize(raw))
        XCTAssertThrowsError(try LisaApplicationDiskDeserializer.deserialize(raw))
    }

    func testClearsToolMetadataWhenOfficeSystemLabelIsAbsent() throws {
        let original = try serializedImage(version: 0x000f, hasMasterLabel: false)
        let originalImage = try DiskImage(data: original)
        let result = try LisaApplicationDiskDeserializer.deserialize(original)
        let updated = try DiskImage(data: result.image)

        XCTAssertEqual(result.report.toolRecordsCleared, 2)
        XCTAssertFalse(result.report.diskSerialCleared)
        XCTAssertEqual(updated.sectors.subdata(in: (28 * 512 + 0xcc)..<(28 * 512 + 0xd0)),
                       originalImage.sectors.subdata(in: (28 * 512 + 0xcc)..<(28 * 512 + 0xd0)))
        try LisaApplicationDiskDeserializer.validateDeserialized(result.image)
    }

    func testSaveCreatesVerifiedCopyWithoutOverwritingExistingOutput() throws {
        let original = try serializedImage(version: 0x000f)
        let expected = try LisaApplicationDiskDeserializer.deserialize(original)
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacFloppy-deserialized-\(UUID().uuidString).dc42")
        defer { try? FileManager.default.removeItem(at: output) }

        let report = try LisaImageSave.saveDeserializedCopy(original, to: output)
        XCTAssertEqual(report, expected.report)
        XCTAssertEqual(try Data(contentsOf: output), expected.image)
        XCTAssertThrowsError(try LisaImageSave.saveDeserializedCopy(original, to: output))
    }

    func testDeserializesProvidedLisaApplicationImageWhenConfigured() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_SERIALIZED_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_SERIALIZED_SAMPLE to a serialized Lisa OS 2/3 application image.")
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let output = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacFloppy-deserialized-sample-\(UUID().uuidString).dc42")
        defer { try? FileManager.default.removeItem(at: output) }

        let report = try LisaImageSave.saveDeserializedCopy(original, to: output)
        let result = try Data(contentsOf: output)

        XCTAssertGreaterThan(report.toolRecordsCleared, 0)
        XCTAssertNotEqual(result, original)
        try LisaApplicationDiskDeserializer.validateDeserialized(result)
    }

    func testRefusesProvidedImageWithoutRecognizedToolRecordWhenConfigured() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_UNSUPPORTED_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_UNSUPPORTED_SAMPLE to a Lisa image without a recognized tool record.")
        }
        let image = try Data(contentsOf: URL(fileURLWithPath: path))

        XCTAssertFalse(LisaApplicationDiskDeserializer.canDeserialize(image))
        XCTAssertThrowsError(try LisaApplicationDiskDeserializer.deserialize(image))
    }

    private func serializedImage(version: UInt16, diskSerial: UInt32 = 0x01020304,
                                 firstToolName: String = "{T13}obj",
                                 secondToolName: String = "{T2}obj",
                                 hasMasterLabel: Bool = true) throws -> Data {
        let sectorCount = 800
        var sectors = Data(repeating: 0, count: sectorCount * 512)
        var tags = Data(repeating: 0, count: sectorCount * 12)

        let masterOffset = 28 * 512
        put16(version, at: masterOffset, in: &sectors)
        if hasMasterLabel {
            sectors.replaceSubrange((masterOffset + 0x0d)..<(masterOffset + 0x0d + 13),
                                    with: Data("Office System".utf8))
            tags[28 * 12 + 4] = 0
            tags[28 * 12 + 5] = 1
        }
        put32(diskSerial, at: masterOffset + 0xcc, in: &sectors)

        setToolRecord(firstToolName, serial: 0x11223344, flags: 0x1234,
                      sector: 32, sectors: &sectors, tags: &tags)
        setToolRecord(secondToolName, serial: 0, flags: 0x0001,
                      sector: 33, sectors: &sectors, tags: &tags)
        setToolRecord("{T14}other", serial: 0x55667788, flags: 0x4321,
                      sector: 34, sectors: &sectors, tags: &tags)
        setToolRecord("{D105T3}obj", serial: 0x99aabbcc, flags: 0x8765,
                      sector: 35, sectors: &sectors, tags: &tags)

        var header = Data(repeating: 0, count: 84)
        put32(UInt32(sectors.count), at: 64, in: &header)
        put32(UInt32(tags.count), at: 68, in: &header)
        header[80] = 0
        header[81] = 1
        put16(0x0100, at: 82, in: &header)
        put32(checksum(sectors), at: 72, in: &header)
        put32(checksum(Data(tags.dropFirst(12))), at: 76, in: &header)
        header.append(sectors)
        header.append(tags)
        return header
    }

    private func setToolRecord(_ name: String, serial: UInt32, flags: UInt16, sector: Int,
                               sectors: inout Data, tags: inout Data) {
        let offset = sector * 512
        let bytes = Data(name.utf8)
        sectors[offset] = UInt8(bytes.count)
        sectors.replaceSubrange((offset + 1)..<(offset + 1 + bytes.count), with: bytes)
        put32(serial, at: offset + 0x42, in: &sectors)
        put16(flags, at: offset + 0x48, in: &sectors)
        tags[sector * 12 + 4] = 0xff
    }

    private func put16(_ value: UInt16, at offset: Int, in data: inout Data) {
        data[offset] = UInt8(truncatingIfNeeded: value >> 8)
        data[offset + 1] = UInt8(truncatingIfNeeded: value)
    }

    private func put32(_ value: UInt32, at offset: Int, in data: inout Data) {
        for index in 0..<4 {
            data[offset + index] = UInt8(truncatingIfNeeded: value >> (24 - index * 8))
        }
    }

    private func checksum(_ data: Data) -> UInt32 {
        var sum: UInt32 = 0
        for offset in stride(from: 0, to: data.count, by: 2) {
            sum = sum &+ (UInt32(data[offset]) << 8 | UInt32(data[offset + 1]))
            sum = (sum >> 1) | (sum << 31)
        }
        return sum
    }
}
