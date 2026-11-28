import XCTest
import Foundation
import Darwin
@testable import HFSCore
import FloppyIO

final class HFSCoreTests: XCTestCase {
    func testRecoveryHidesDamagedHFSFileAndDisablesWrites() throws {
        var image = Fixture.image()
        let healthy = try HFSVolume(data: image)
        let bad = try healthy.entry(id: 16)
        image.put32(1, at: 3072 + bad.catalogOffset + 30)
        XCTAssertThrowsError(try HFSVolume(data: image))
        let volume = try HFSVolume(data: image, recovering: true)
        XCTAssertThrowsError(try volume.entry(id: 16))
        XCTAssertTrue(volume.recoveryWarnings.contains { $0.contains("Read Me") })
        XCTAssertEqual(try volume.data(for: volume.entry(id: 18)), Data("OK".utf8))
        XCTAssertFalse(volume.supportsForkReplacement)
        XCTAssertThrowsError(try volume.addingFolder(name: "New"))
        XCTAssertThrowsError(try volume.replacingFork(id: 18, fork: .data, with: Data("OK".utf8)))
        var damagedTree = image
        damagedTree.put32(1, at: 4096)
        XCTAssertThrowsError(try HFSVolume(data: damagedTree, recovering: true))
    }

    func testDiskCopyImageLoadingAndContainerPreservingEdits() throws {
        let image = Fixture.diskCopyImage()
        XCTAssertEqual(image.count, 1_474_644)
        XCTAssertNotEqual(image.count % 512, 0)
        let volume = try HFSVolume(data: image)
        XCTAssertEqual(volume.imageFormat, .diskCopy42)
        XCTAssertEqual(volume.volumeName, "Test Disk")
        XCTAssertEqual(volume.entries.map(\.id), [2, 16, 17, 18])
        XCTAssertEqual(try volume.data(for: volume.entry(id: 16)), Fixture.dataFork)
        XCTAssertEqual(try volume.data(for: volume.entry(id: 16), fork: .resource), Fixture.resourceFork)
        XCTAssertEqual(try volume.entry(id: 16).finderInfo, Fixture.finderInfo)
        let replacement = Data("NEW RSRC".utf8)
        let modified = try volume.replacingFork(id: 16, fork: .resource, with: replacement)
        XCTAssertEqual(modified.count, image.count)
        XCTAssertEqual(modified.prefix(72), image.prefix(72))
        XCTAssertEqual(modified[76..<84], image[76..<84])
        XCTAssertEqual(try Binary(bytes: modified).u32(72),
                       Fixture.diskCopyChecksum(Data(modified.dropFirst(84))))
        let reopened = try HFSVolume(data: modified)
        XCTAssertEqual(reopened.imageFormat, .diskCopy42)
        XCTAssertEqual(try reopened.data(for: reopened.entry(id: 16), fork: .resource), replacement)
        XCTAssertEqual(try reopened.data(for: reopened.entry(id: 16)), Fixture.dataFork)
        XCTAssertEqual(try reopened.entry(id: 16).finderInfo, Fixture.finderInfo)
        XCTAssertEqual(try HFSVolume(data: Fixture.image()).imageFormat, .raw)
        var rawWithCoincidentalMagic = Fixture.image()
        rawWithCoincidentalMagic.put16(0x0100, at: 82)
        XCTAssertEqual(try HFSVolume(data: rawWithCoincidentalMagic).imageFormat, .raw)
    }

    func testDiskCopyRejectsCorruptContainersAndKeepsTagsReadOnly() throws {
        let image = Fixture.diskCopyImage()
        var variants = [Data(image.dropLast()), image + Data([0])]
        var invalid = image
        invalid.put32(1_474_048, at: 64); variants.append(invalid)
        invalid = image; invalid[80] = 1; variants.append(invalid)
        invalid = image; invalid.put32(12, at: 68); variants.append(invalid)
        invalid = image; invalid[72] ^= 1; variants.append(invalid)
        invalid = image; invalid[84 + 4608] ^= 1; variants.append(invalid)
        invalid = image; invalid.put32(1, at: 76); variants.append(invalid)
        invalid = image; invalid.put16(0, at: 82); variants.append(invalid)
        for variant in variants {
            XCTAssertThrowsError(try HFSVolume(data: variant)) {
                XCTAssertTrue(String(describing: $0).contains("Disk Copy 4.2"), "\($0)")
            }
        }
        let tagged = Fixture.diskCopyImage(withTags: true)
        let volume = try HFSVolume(data: tagged)
        XCTAssertEqual(try volume.data(for: volume.entry(id: 16)), Fixture.dataFork)
        XCTAssertFalse(volume.supportsForkReplacement)
        XCTAssertThrowsError(try volume.replacingFork(id: 16, fork: .resource, with: Fixture.resourceFork))
        var firstTagChanged = tagged
        firstTagChanged[84 + 1_474_560] ^= 1
        XCTAssertNoThrow(try HFSVolume(data: firstTagChanged)) // DC42 excludes the first 12 tag bytes.
        invalid = tagged
        invalid[84 + 1_474_560 + 12] ^= 1
        XCTAssertThrowsError(try HFSVolume(data: invalid)) {
            XCTAssertTrue(String(describing: $0).contains("tag checksum"))
        }
        var notHFS = Fixture.image()
        notHFS.put16(0x1234, at: 1024)
        XCTAssertThrowsError(try HFSVolume(data: Fixture.diskCopyImage(sectors: notHFS))) {
            XCTAssertTrue(String(describing: $0).contains("no classic HFS"))
        }
        XCTAssertThrowsError(try HFSVolume(data: Data([0x1f, 0x8b]) + Data(repeating: 0, count: 2048))) {
            XCTAssertTrue(String(describing: $0).contains("decompress"))
        }
    }

    func testCatalogAndFragmentedForks() throws {
        let volume = try HFSVolume(data: Fixture.image())
        XCTAssertEqual(volume.volumeName, "Test Disk")
        XCTAssertEqual(volume.entries.map(\.id), [2, 16, 17, 18])
        XCTAssertEqual(try volume.entry(id: 18).name, "Caf\u{00e9}/Test")
        XCTAssertEqual(try volume.entry(id: 18).parentID, 17)
        XCTAssertEqual(try volume.data(for: volume.entry(id: 16)), Fixture.dataFork)
        XCTAssertEqual(try volume.data(for: volume.entry(id: 16), fork: .resource), Fixture.resourceFork)
        XCTAssertEqual(try volume.entry(id: 16).finderInfo, Fixture.finderInfo)
        XCTAssertThrowsError(try volume.data(for: volume.entry(id: 2)))
        let prefixed = Data([0]) + Fixture.image()
        XCTAssertEqual(try HFSVolume(data: prefixed.dropFirst()).volumeName, "Test Disk")
    }

    func testRejectsMalformedStructures() {
        var variants: [Data] = []
        var data = Fixture.image()
        data.put16(0x482b, at: 1024); variants.append(data)
        data = Fixture.image(); data.put32(0, at: 1044); variants.append(data)
        data = Fixture.image(); data.put16(65535, at: 1042); variants.append(data)
        data = Fixture.image(); data.put32(1, at: 4096); variants.append(data) // leaf cycle
        data = Fixture.image(); data.put16(513, at: 3584 + 508); variants.append(data)
        data = Fixture.image(); data.put32(2, at: 2048 + 20); variants.append(data) // wrong record count
        data = Fixture.image(); data.put32(99, at: 2560 + 14 + 2); variants.append(data) // missing overflow
        data = Fixture.image(); data.put32(16, at: 4096 + 14 + 2); variants.append(data) // parent is a file
        variants.append(Data(Fixture.image().prefix(2048)))
        for variant in variants { XCTAssertThrowsError(try HFSVolume(data: variant)) }
    }

    func testSameLengthWritePreservesOtherForksAndMetadata() throws {
        let original = Fixture.image()
        let volume = try HFSVolume(data: original)
        let replacement = Data(repeating: 0x5a, count: 1600)
        let changed = try volume.replacingFork(id: 16, fork: .data, with: replacement,
                                               modifiedAt: Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertEqual(original, Fixture.image())
        XCTAssertEqual(changed.count, original.count)
        let newVolume = try HFSVolume(data: changed)
        XCTAssertEqual(try newVolume.data(for: newVolume.entry(id: 16)), replacement)
        XCTAssertEqual(try newVolume.data(for: newVolume.entry(id: 16), fork: .resource), Fixture.resourceFork)
        XCTAssertEqual(try newVolume.entry(id: 16).finderInfo, Fixture.finderInfo)
        XCTAssertEqual(try newVolume.data(for: newVolume.entry(id: 18)), Data("OK".utf8))
        XCTAssertEqual(try newVolume.entry(id: 16).modifiedAt, Date(timeIntervalSince1970: 1_700_000_000))
        // Only target extents, catalog modification date and MDB modification/write count may change.
        let allowed = [4608..<5120, 5632..<6144, 6656..<7168, 7680..<7744,
                       1030..<1034, 1094..<1098,
                       (changed.count - 1018)..<(changed.count - 1014),
                       (changed.count - 954)..<(changed.count - 950)]
        var differences = Set<Int>()
        for index in changed.indices where changed[index] != original[index] { differences.insert(index) }
        let catalogDifferences = differences.filter { (3584..<4096).contains($0) }
        XCTAssertLessThanOrEqual(catalogDifferences.count, 4)
        for index in differences.subtracting(catalogDifferences) {
            XCTAssertTrue(allowed.contains { $0.contains(index) }, "Unexpected change at \(index)")
        }
        let resourceReplacement = Data("NEW RSRC".utf8)
        let resourceChanged = try volume.replacingFork(id: 16, fork: .resource, with: resourceReplacement)
        let resourceVolume = try HFSVolume(data: resourceChanged)
        XCTAssertEqual(try resourceVolume.data(for: resourceVolume.entry(id: 16)), Fixture.dataFork)
        XCTAssertEqual(try resourceVolume.data(for: resourceVolume.entry(id: 16), fork: .resource), resourceReplacement)
    }

    func testUnsafeWritesAreRefused() throws {
        let volume = try HFSVolume(data: Fixture.image())
        XCTAssertThrowsError(try volume.replacingFork(id: 16, fork: .data, with: Data([1])))
        var dirty = Fixture.image()
        dirty.put16(0, at: 1034)
        XCTAssertThrowsError(try HFSVolume(data: dirty).replacingFork(id: 16, fork: .resource, with: Fixture.resourceFork))
        var locked = Fixture.image()
        locked.put16(0x8100, at: 1034)
        XCTAssertThrowsError(try HFSVolume(data: locked).replacingFork(id: 16, fork: .resource, with: Fixture.resourceFork))
        var bitmap = Fixture.image()
        bitmap[1536] &= ~UInt8(0x04) // resource block 5? block 5 is data
        XCTAssertThrowsError(try HFSVolume(data: bitmap).replacingFork(id: 16, fork: .resource, with: Fixture.resourceFork))
        var overlap = Fixture.image()
        overlap.putExtent(start: 5, count: 1, at: 2560 + 14 + 8)
        XCTAssertThrowsError(try HFSVolume(data: overlap).replacingFork(id: 16, fork: .data, with: Fixture.dataFork))
    }

    func testNativeExportAndNoOverwrite() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let destination = directory.appendingPathComponent("Export")
        try HFSExport.export(HFSVolume(data: Fixture.image()), to: destination)
        let file = destination.appendingPathComponent("Read Me")
        XCTAssertEqual(try Data(contentsOf: file), Fixture.dataFork)
        XCTAssertEqual(try Data(contentsOf: file.appendingPathComponent("..namedfork/rsrc")), Fixture.resourceFork)
        var finder = Data(count: 32)
        let count = finder.withUnsafeMutableBytes { getxattr(file.path, "com.apple.FinderInfo", $0.baseAddress, 32, 0, 0) }
        XCTAssertEqual(count, 32)
        XCTAssertEqual(finder, Fixture.finderInfo)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("Folder/Caf\u{00e9}:Test")), Data("OK".utf8))
        XCTAssertThrowsError(try HFSExport.export(HFSVolume(data: Fixture.image()), to: destination))
        XCTAssertEqual(try Data(contentsOf: file), Fixture.dataFork)
        let output = directory.appendingPathComponent("Test.img")
        try MediaIO.create(Fixture.image(), at: output)
        XCTAssertThrowsError(try MediaIO.create(Data([1]), at: output))
        XCTAssertEqual(try MediaIO.readImage(output), Fixture.image())
        let symlink = directory.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: output)
        XCTAssertThrowsError(try MediaIO.readImage(symlink))
        XCTAssertThrowsError(try MediaIO.restore(image: output, device: "/dev/disk999",
                                               confirmation: "/dev/disk998", backup: directory.appendingPathComponent("Backup")))
    }

    func testCLIEndToEnd() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let image = directory.appendingPathComponent("Original.img")
        try MediaIO.create(Fixture.image(), at: image)
        let executable = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("macfloppy")
        func invoke(_ arguments: [String]) throws -> (Int32, String) {
            let process = Process()
            process.executableURL = executable
            process.arguments = arguments
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return (process.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let inspected = try invoke(["inspect", image.path])
        XCTAssertEqual(inspected.0, 0)
        XCTAssertTrue(inspected.1.contains("Classic HFS: Test Disk"))
        let listed = try invoke(["list", image.path])
        XCTAssertEqual(listed.0, 0)
        let lines = listed.1.split(separator: "\n")
        XCTAssertEqual(lines.count, 4)
        for line in lines {
            XCTAssertNotNil(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
        }
        let resource = directory.appendingPathComponent("Resource")
        XCTAssertEqual(try invoke(["fork", image.path, "16", "resource", resource.path]).0, 0)
        XCTAssertEqual(try MediaIO.readFile(resource), Fixture.resourceFork)
        let replacement = directory.appendingPathComponent("Replacement")
        try MediaIO.create(Data("REPLACED".utf8), at: replacement)
        let modified = directory.appendingPathComponent("Modified.img")
        XCTAssertEqual(try invoke(["replace-fork", image.path, "16", "resource", replacement.path, modified.path]).0, 0)
        let changed = try HFSVolume(data: MediaIO.readImage(modified))
        XCTAssertEqual(try changed.data(for: changed.entry(id: 16), fork: .resource), Data("REPLACED".utf8))
        XCTAssertEqual(try MediaIO.readImage(image), Fixture.image())
        XCTAssertNotEqual(try invoke(["replace-fork", image.path, "16", "data", replacement.path,
                                     directory.appendingPathComponent("Invalid.img").path]).0, 0)
        XCTAssertNotEqual(try invoke(["capture", "--device", "/dev/disk1s1", "--output", modified.path]).0, 0)
        let diskCopy = directory.appendingPathComponent("Original.image")
        try MediaIO.create(Fixture.diskCopyImage(), at: diskCopy)
        let diskCopyInfo = try invoke(["inspect", diskCopy.path])
        XCTAssertEqual(diskCopyInfo.0, 0, diskCopyInfo.1)
        XCTAssertTrue(diskCopyInfo.1.contains("Image format: Disk Copy 4.2"))
        let diskCopyResource = directory.appendingPathComponent("DiskCopyResource")
        XCTAssertEqual(try invoke(["fork", diskCopy.path, "16", "resource", diskCopyResource.path]).0, 0)
        XCTAssertEqual(try MediaIO.readFile(diskCopyResource), Fixture.resourceFork)
        let diskCopyOutput = directory.appendingPathComponent("Modified.image")
        XCTAssertEqual(try invoke(["replace-fork", diskCopy.path, "16", "resource", replacement.path, diskCopyOutput.path]).0, 0)
        let changedDiskCopy = try HFSVolume(data: MediaIO.readImage(diskCopyOutput))
        XCTAssertEqual(changedDiskCopy.imageFormat, .diskCopy42)
        XCTAssertEqual(try changedDiskCopy.data(for: changedDiskCopy.entry(id: 16), fork: .resource), Data("REPLACED".utf8))
        let diskCopyExport = directory.appendingPathComponent("DiskCopyExport")
        XCTAssertEqual(try invoke(["extract", diskCopy.path, diskCopyExport.path]).0, 0)
        XCTAssertEqual(try Data(contentsOf: diskCopyExport.appendingPathComponent("Read Me/..namedfork/rsrc")), Fixture.resourceFork)
        // DC42 bytes must never be treated as raw sectors by the destructive restore path.
        let restore = try invoke(["restore", diskCopy.path, "--device", "/dev/disk999",
                                  "--confirm-erase", "/dev/disk999", "--backup", directory.appendingPathComponent("Backup").path])
        XCTAssertNotEqual(restore.0, 0)
        XCTAssertTrue(restore.1.contains("raw image"), restore.1)
    }
}
