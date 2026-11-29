import XCTest
import Darwin
@testable import HFSCore
import FloppyIO

final class ImageInsertionTests: XCTestCase {
    private let date = Date(timeIntervalSince1970: 1_700_000_000)

    func testResizingHFSResourceForkPreservesOtherContents() throws {
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Disk", createdAt: date))
        let sectors = try blank.addingFiles([
            HFSFileToImport(name: "Target", dataFork: Data([1]), resourceFork: Data([2]),
                            createdAt: date, modifiedAt: date),
            HFSFileToImport(name: "Other", dataFork: Data([3]), resourceFork: Data([4]),
                            createdAt: date, modifiedAt: date)
        ], modifiedAt: date)
        for diskCopy in [false, true] {
            let source = diskCopy ? Fixture.diskCopyImage(sectors: sectors) : sectors
            let original = try HFSVolume(data: source)
            let target = try XCTUnwrap(original.entries.first { $0.name == "Target" })
            for size in [0, 1, 513, 4000] {
                let bytes = Data((0..<size).map { UInt8($0 % 251) })
                let result = try original.resizingHFSResourceFork(id: target.id, with: bytes, modifiedAt: date)
                let copy = try HFSVolume(data: result)
                XCTAssertEqual(copy.imageFormat, original.imageFormat)
                XCTAssertEqual(try copy.data(for: copy.entry(id: target.id), fork: .resource), bytes)
                XCTAssertEqual(try copy.data(for: copy.entry(id: target.id)), Data([1]))
                try copy.validateWriteAllocation()
            }
            XCTAssertThrowsError(try original.resizingHFSResourceFork(id: target.id,
                with: Data(repeating: 0, count: sectors.count), modifiedAt: date))
            XCTAssertEqual(original.sectorData, sectors)
        }
        let tagged = try HFSVolume(data: Fixture.diskCopyImage(sectors: sectors, withTags: true))
        XCTAssertThrowsError(try tagged.resizingHFSResourceFork(id: 16, with: Data(), modifiedAt: date))
        var locked = sectors
        locked.put16(0x0180, at: 1034)
        XCTAssertThrowsError(try HFSVolume(data: locked).resizingHFSResourceFork(id: 16, with: Data(), modifiedAt: date))
        let withLockedFile = try HFSVolume(data: blank.addingFiles([
            HFSFileToImport(name: "Locked", dataFork: Data(), resourceFork: Data([1]), locked: true)
        ], modifiedAt: date))
        let lockedFile = try XCTUnwrap(withLockedFile.entries.first { $0.name == "Locked" })
        XCTAssertThrowsError(try withLockedFile.resizingHFSResourceFork(id: lockedFile.id, with: Data(), modifiedAt: date))
    }

    func testResizingHFSResourceForkHandlesOverflowExtents() throws {
        let volume = try HFSVolume(data: fragmentedImage())
        let bytes = Data(repeating: 0x5a, count: 8 * 512)
        let added = try HFSVolume(data: volume.addingFiles([
            HFSFileToImport(name: "Fragmented", dataFork: bytes, resourceFork: bytes,
                            createdAt: date, modifiedAt: date)
        ], modifiedAt: date))
        let target = try XCTUnwrap(added.entries.first { $0.name == "Fragmented" })
        XCTAssertNotNil(added.overflow[ExtentKey(id: target.id, resource: true, start: 3)])
        let resized = try HFSVolume(data: added.resizingHFSResourceFork(id: target.id, with: Data([7]), modifiedAt: date))
        XCTAssertEqual(try resized.data(for: resized.entry(id: target.id)), bytes)
        XCTAssertEqual(try resized.data(for: resized.entry(id: target.id), fork: .resource), Data([7]))
        XCTAssertFalse(resized.overflow.keys.contains { $0.id == target.id && $0.resource })
        try resized.validateWriteAllocation()
        let grown = try HFSVolume(data: resized.resizingHFSResourceFork(id: target.id, with: bytes, modifiedAt: date))
        XCTAssertNotNil(grown.overflow[ExtentKey(id: target.id, resource: true, start: 3)])
        XCTAssertEqual(try grown.data(for: grown.entry(id: target.id)), bytes)
        XCTAssertEqual(try grown.data(for: grown.entry(id: target.id), fork: .resource), bytes)
        try grown.validateWriteAllocation()
    }

    func testResizingFinderDesktopOnProvidedHFSImageWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_HFS_DESKTOP_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_HFS_DESKTOP_SAMPLE to a Finder desktop test image.")
        }
        let source = try Data(contentsOf: URL(fileURLWithPath: path))
        let volume = try HFSVolume(data: source)
        let desktop = try XCTUnwrap(volume.entries.first { $0.name == "Desktop" && $0.parentID == 2 })
        let oldResources = try volume.data(for: desktop, fork: .resource)
        let fork = try ClassicResourceFork(data: oldResources)
        let appl = try XCTUnwrap(fork.resource(type: 0x4150504c, id: 0))
        let replacement = try fork.addingResource(type: 0x54455354, id: 128, name: nil,
                                                   payload: Data(repeating: 0x5a, count: 1024))
        let image = try volume.resizingHFSResourceFork(id: desktop.id, with: replacement, modifiedAt: date)
        let copy = try HFSVolume(data: image)
        let newResources = try ClassicResourceFork(data: copy.data(for: copy.entry(id: desktop.id), fork: .resource))
        XCTAssertEqual(newResources.resource(type: 0x4150504c, id: 0), appl)
        XCTAssertEqual(newResources.resource(type: 0x54455354, id: 128), Data(repeating: 0x5a, count: 1024))
        let application = try XCTUnwrap(volume.entries.first { $0.name == "MacPaint 2.0" })
        let renamed = try HFSVolume(data: volume.changingItem(id: application.id, name: "Paint",
                                                             modifiedAt: date))
        let renamedDesktop = try renamed.entry(id: desktop.id)
        let renamedResources = try ClassicResourceFork(data: renamed.data(for: renamedDesktop, fork: .resource))
        let renamedApplications = try XCTUnwrap(renamedResources.resource(type: 0x4150504c, id: 0))
        XCTAssertNotNil(renamedApplications.range(of: Data("Paint".utf8)))
        XCTAssertNil(renamedApplications.range(of: Data("MacPaint 2.0".utf8)))
        XCTAssertNotNil(renamedApplications.range(of: Data("MACBILLBoard 4.0".utf8)))
        let deleted = try HFSVolume(data: volume.deletingItem(id: application.id, modifiedAt: date))
        let deletedDesktop = try deleted.entry(id: desktop.id)
        let deletedResources = try ClassicResourceFork(data: deleted.data(for: deletedDesktop, fork: .resource))
        let remainingApplications = try XCTUnwrap(deletedResources.resource(type: 0x4150504c, id: 0))
        XCTAssertNil(remainingApplications.range(of: Data("MacPaint 2.0".utf8)))
        XCTAssertNotNil(remainingApplications.range(of: Data("MACBILLBoard 4.0".utf8)))
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), source)
        try copy.validateWriteAllocation()
    }

    func testRenamingAndMovingApplicationUpdatesFinderDesktop() throws {
        func applicationRecord(_ creator: String, _ parent: UInt32, _ name: String) -> Data {
            let bytes = Data(name.utf8)
            var record = Data(repeating: 0, count: (9 + bytes.count + 1) & ~1)
            record.replaceSubrange(0..<4, with: Data(creator.utf8))
            record.put32(parent, at: 4)
            record[8] = UInt8(bytes.count)
            record.replaceSubrange(9..<(9 + bytes.count), with: bytes)
            return record
        }
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Disk", createdAt: date))
        let withFolder = try HFSVolume(data: blank.addingFolder(name: "Folder", modifiedAt: date))
        let folder = try XCTUnwrap(withFolder.entries.first { $0.name == "Folder" })
        let oldRecord = applicationRecord("TEST", 2, "Old")
        let otherRecord = applicationRecord("OTHR", 2, "Other")
        let empty = try ClassicResourceFork.empty()
        var resources = try empty.addingResource(type: 0x4150504c, id: 0, name: nil,
                                                 payload: oldRecord + otherRecord)
        let withApplications = try ClassicResourceFork(data: resources)
        resources = try withApplications.addingResource(type: 0x46434d54, id: 123, name: nil, payload: Data([1, 120]))
        var desktopInfo = Data(repeating: 0, count: 32)
        desktopInfo.replaceSubrange(0..<8, with: Data("FNDRERIK".utf8))
        var appInfo = Data(repeating: 0, count: 32)
        appInfo.replaceSubrange(0..<8, with: Data("APPLTEST".utf8))
        let original = try HFSVolume(data: withFolder.addingFiles([
            HFSFileToImport(name: "Desktop", dataFork: Data(), resourceFork: resources, finderInfo: desktopInfo),
            HFSFileToImport(name: "Old", dataFork: Data([42]), finderInfo: appInfo)
        ], modifiedAt: date))
        let app = try XCTUnwrap(original.entries.first { $0.name == "Old" })
        var newAppInfo = Data(repeating: 0, count: 32)
        newAppInfo.replaceSubrange(0..<8, with: Data("APPLNEWC".utf8))
        let added = try HFSVolume(data: original.addingFiles([
            HFSFileToImport(name: "Added", dataFork: Data([3]), finderInfo: newAppInfo)
        ], to: folder.id, modifiedAt: date))
        let addedDesktop = try XCTUnwrap(added.entries.first(where: \.isFinderDesktop))
        let addedFork = try ClassicResourceFork(data: added.data(for: addedDesktop, fork: .resource))
        XCTAssertEqual(addedFork.resource(type: 0x4150504c, id: 0),
                       applicationRecord("NEWC", folder.id, "Added") + oldRecord + otherRecord)
        XCTAssertEqual(addedFork.resource(type: 0x46434d54, id: 123), Data([1, 120]))
        let addedApp = try XCTUnwrap(added.entries.first { $0.name == "Added" })
        let deletedAdded = try HFSVolume(data: added.deletingItem(id: addedApp.id, modifiedAt: date))
        let deletedDesktop = try XCTUnwrap(deletedAdded.entries.first(where: \.isFinderDesktop))
        let deletedFork = try ClassicResourceFork(data: deletedAdded.data(for: deletedDesktop, fork: .resource))
        XCTAssertEqual(deletedFork.resource(type: 0x4150504c, id: 0), oldRecord + otherRecord)
        XCTAssertThrowsError(try original.addingFiles([
            HFSFileToImport(name: "Another Copy", dataFork: Data(), finderInfo: appInfo)
        ], to: folder.id, modifiedAt: date))
        let result = try HFSVolume(data: original.changingItem(id: app.id, name: "New Name",
                                                               parentID: folder.id, modifiedAt: date))
        let desktop = try XCTUnwrap(result.entries.first(where: \.isFinderDesktop))
        let after = try ClassicResourceFork(data: result.data(for: desktop, fork: .resource))
        XCTAssertEqual(after.resource(type: 0x4150504c, id: 0),
                       applicationRecord("TEST", folder.id, "New Name") + otherRecord)
        XCTAssertEqual(after.resource(type: 0x46434d54, id: 123), Data([1, 120]))
        XCTAssertEqual(try result.data(for: result.entry(id: app.id)), Data([42]))
        let removed = try HFSVolume(data: result.deletingItem(id: folder.id, modifiedAt: date))
        let survivingDesktop = try XCTUnwrap(removed.entries.first(where: \.isFinderDesktop))
        let afterRemoval = try ClassicResourceFork(data: removed.data(for: survivingDesktop, fork: .resource))
        XCTAssertEqual(afterRemoval.resource(type: 0x4150504c, id: 0), otherRecord)
        XCTAssertEqual(afterRemoval.resource(type: 0x46434d54, id: 123), Data([1, 120]))

        let originalDesktop = try XCTUnwrap(original.entries.first(where: \.isFinderDesktop))
        let originalFork = try ClassicResourceFork(data: original.data(for: originalDesktop, fork: .resource))
        let conflicting = oldRecord + otherRecord + applicationRecord("TEST", folder.id, "New Name")
        let conflictFork = try originalFork.addingResource(type: 0x4150504c, id: 0, name: nil,
                                                           payload: conflicting, replacing: true)
        let conflictVolume = try HFSVolume(data: original.resizingHFSResourceFork(id: originalDesktop.id,
                                                                                 with: conflictFork, modifiedAt: date))
        XCTAssertThrowsError(try conflictVolume.changingItem(id: app.id, name: "New Name",
                                                              parentID: folder.id, modifiedAt: date))
        XCTAssertEqual(try conflictVolume.entry(id: app.id).name, "Old")

        let locked = try HFSVolume(data: withFolder.addingFiles([
            HFSFileToImport(name: "Desktop", dataFork: Data(), resourceFork: resources,
                            finderInfo: desktopInfo, locked: true),
            HFSFileToImport(name: "Old", dataFork: Data([42]), finderInfo: appInfo)
        ], modifiedAt: date))
        let lockedApp = try XCTUnwrap(locked.entries.first { $0.name == "Old" })
        XCTAssertThrowsError(try locked.changingItem(id: lockedApp.id, name: "New", modifiedAt: date))
        XCTAssertThrowsError(try locked.deletingItem(id: lockedApp.id, modifiedAt: date))
    }

    func testAddingHFSApplicationCreatesMissingLocationResource() throws {
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Disk", createdAt: date))
        var desktopInfo = Data(repeating: 0, count: 32)
        desktopInfo.replaceSubrange(0..<8, with: Data("FNDRERIK".utf8))
        let empty = try ClassicResourceFork.empty()
        let desktopResources = try empty.addingResource(type: 0x46434d54, id: 123, name: nil,
                                                         payload: Data([1, 120]))
        let withDesktop = try HFSVolume(data: blank.addingFiles([
            HFSFileToImport(name: "Desktop", dataFork: Data(), resourceFork: desktopResources, finderInfo: desktopInfo)
        ], modifiedAt: date))
        var info = Data(repeating: 0, count: 32)
        info.replaceSubrange(0..<8, with: Data("APPLTEST".utf8))
        let added = try HFSVolume(data: withDesktop.addingFiles([
            HFSFileToImport(name: "Application", dataFork: Data([1]), finderInfo: info)
        ], modifiedAt: date))
        let desktop = try XCTUnwrap(added.entries.first(where: \.isFinderDesktop))
        let resource = try ClassicResourceFork(data: added.data(for: desktop, fork: .resource))
        var expected = Data("TEST".utf8) + Data(repeating: 0, count: 4) + Data([11]) + Data("Application".utf8)
        expected.put32(2, at: 4)
        XCTAssertEqual(resource.resource(type: 0x4150504c, id: 0), expected)
        XCTAssertEqual(resource.resource(type: 0x46434d54, id: 123), Data([1, 120]))
    }

    func testRenameHFSVolumePreservesBootBlocksFilesAndCatalog() throws {
        for capacity in [HFSFloppyCapacity.doubleDensity800K, .highDensity1440K] {
            let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Untitled", capacity: capacity))
            var sectors = try blank.addingFiles([
                HFSFileToImport(name: "Document", dataFork: Data([1, 2]), resourceFork: Data([3]))
            ])
            sectors.replaceSubrange(0..<4, with: [0x4c, 0x4b, 0x12, 0x34])
            let input = Fixture.diskCopyImage(sectors: sectors)
            let volume = try HFSVolume(data: input)
            let changed = try volume.renamingVolume("Caf\u{00e9}", modifiedAt: date)
            let result = try HFSVolume(data: changed)
            XCTAssertEqual(result.imageFormat, .diskCopy42)
            XCTAssertEqual(result.volumeName, "Caf\u{00e9}")
            XCTAssertEqual(try result.entry(id: 2).name, "Caf\u{00e9}")
            XCTAssertEqual(result.sectorData.prefix(1024), sectors.prefix(1024))
            XCTAssertEqual(result.sectorData[1024..<1536], result.sectorData[(sectors.count - 1024)..<(sectors.count - 512)])
            let file = try XCTUnwrap(result.entries.first { $0.name == "Document" })
            XCTAssertEqual(try result.data(for: file), Data([1, 2]))
            XCTAssertEqual(try result.data(for: file, fork: .resource), Data([3]))
            XCTAssertNoThrow(try result.addingFiles([HFSFileToImport(name: "Another", dataFork: Data())]))
            XCTAssertThrowsError(try volume.renamingVolume(""))
            XCTAssertThrowsError(try volume.renamingVolume(String(repeating: "a", count: 28)))
            XCTAssertThrowsError(try HFSVolume(data: Fixture.diskCopyImage(sectors: sectors, withTags: true)).renamingVolume("New"))
            var locked = sectors
            locked.put16(0x0180, at: 1034)
            XCTAssertThrowsError(try HFSVolume(data: locked).renamingVolume("New"))
            locked.put16(0, at: 1034)
            XCTAssertThrowsError(try HFSVolume(data: locked).renamingVolume("New"))
        }
    }

    func testRepairsDamagedLeafOffsetsWithoutChangingRecordsOrForks() throws {
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test", createdAt: date))
        let original = try blank.addingFiles([
            HFSFileToImport(name: "File", dataFork: Data([1, 2]), resourceFork: Data([3]))
        ], modifiedAt: date)
        let r = Binary(bytes: original)
        let leaf = Int(try r.u16(1052)) * 512 + Int(try r.u16(1174)) * 512 + 512
        var damaged = original
        damaged.put16(0xffff, at: leaf + 510)
        damaged.put16(0xffff, at: leaf + 508)
        XCTAssertThrowsError(try HFSVolume(data: damaged))
        for diskCopy in [false, true] {
            let input = diskCopy ? Fixture.diskCopyImage(sectors: damaged) : damaged
            let repaired = try HFSVolume.repairingCatalogLeafOffsets(in: input)
            XCTAssertEqual(repaired, diskCopy ? Fixture.diskCopyImage(sectors: original) : original)
            let volume = try HFSVolume(data: repaired)
            XCTAssertEqual(try volume.data(for: volume.entry(id: 16), fork: .resource), Data([3]))
        }
        XCTAssertThrowsError(try HFSVolume.repairingCatalogLeafOffsets(in: original))
        var unsafe = damaged
        unsafe[leaf + 14] = 250
        XCTAssertThrowsError(try HFSVolume.repairingCatalogLeafOffsets(in: unsafe))
        XCTAssertThrowsError(try HFSVolume.repairingCatalogLeafOffsets(in: Fixture.diskCopyImage(sectors: damaged, withTags: true)))
        for attributes: UInt16 in [0x0000, 0x0180, 0x8100] {
            var refused = damaged
            refused.put16(attributes, at: 1034)
            XCTAssertThrowsError(try HFSVolume.repairingCatalogLeafOffsets(in: refused))
        }
    }

    func testUserProvidedCatalogRepairWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_CATALOG_REPAIR_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_CATALOG_REPAIR_SAMPLE to a source image.")
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        XCTAssertThrowsError(try HFSVolume.repairingCatalogLeafOffsets(in: original)) {
            XCTAssertTrue(String(describing: $0).contains("3W"))
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), original)
    }

    func testCatalogRepairExplainsAdditionalFileMetadataDamage() throws {
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test", createdAt: date))
        var damaged = try blank.addingFiles([
            HFSFileToImport(name: "Damaged File", dataFork: Data([1]))
        ], modifiedAt: date)
        let volume = try HFSVolume(data: damaged)
        let entry = try volume.entry(id: 16)
        let reader = Binary(bytes: damaged)
        let catalog = Int(try reader.u16(1052)) * 512 + Int(try reader.u16(1174)) * 512
        let node = entry.catalogOffset / 512
        damaged.put16(0xffff, at: catalog + node * 512 + 510)
        damaged.put32(1024, at: catalog + entry.catalogOffset + 26)
        damaged.put32(513, at: catalog + entry.catalogOffset + 30)
        XCTAssertThrowsError(try HFSVolume.repairingCatalogLeafOffsets(in: damaged)) {
            let message = String(describing: $0)
            XCTAssertTrue(message.contains("additional damage"))
            XCTAssertTrue(message.contains("“Damaged File” (ID 16, catalog node \(node))"))
            XCTAssertTrue(message.contains("Data fork: 1024 bytes used, 513 bytes allocated"))
            XCTAssertTrue(message.contains("Resource fork: 0 bytes used, 0 bytes allocated"))
            XCTAssertTrue(message.contains("multiples of the 512-byte allocation block size"))
            XCTAssertTrue(message.contains("No repaired image was returned"))
        }
    }

    func testRepairsMultipleCatalogLeafTables() throws {
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Test", createdAt: date))
        let files = (0..<12).map { HFSFileToImport(name: "File\($0)", dataFork: Data([UInt8($0)])) }
        let original = try blank.addingFiles(files, modifiedAt: date)
        let reader = Binary(bytes: original)
        let catalog = Int(try reader.u16(1052)) * 512 + Int(try reader.u16(1174)) * 512
        let first = Int(try reader.u32(catalog + 24))
        let next = Int(try reader.u32(catalog + first * 512))
        XCTAssertNotEqual(next, 0)
        var damaged = original
        damaged.put16(0xffff, at: catalog + first * 512 + 510)
        damaged.put16(0xffff, at: catalog + next * 512 + 508)
        XCTAssertEqual(try HFSVolume.repairingCatalogLeafOffsets(in: damaged), original)
    }

    func testBlankImageGrowthMetadataAndLegacyRepair() throws {
        for capacity in [HFSFloppyCapacity.doubleDensity800K, .highDensity1440K] {
            let image = try HFSVolume.blankFloppyImage(name: "Test", createdAt: date, capacity: capacity)
            let reader = Binary(bytes: image)
            XCTAssertEqual(try reader.u32(1098), 1024)
            XCTAssertEqual(try reader.u32(1102), 1024)
            XCTAssertEqual(try reader.data(1116, 32), Data(repeating: 0, count: 32))
            let volume = try HFSVolume(data: image)
            XCTAssertNil(try volume.repairingLegacyBlankImageMetadata())
            let edited = try volume.addingFiles([HFSFileToImport(name: "File", dataFork: Data([1]),
                                                                resourceFork: Data([2]))], modifiedAt: date)
            var legacy = edited
            legacy.put32(0, at: 1098)
            legacy.put32(0, at: 1102)
            legacy.put32(1024, at: 1128)
            legacy.put32(1024, at: 1132)
            legacy.replaceSubrange((legacy.count - 1024)..<(legacy.count - 512),
                                   with: legacy.subdata(in: 1024..<1536))
            for diskCopy in [false, true] {
                let wrapped = diskCopy ? Fixture.diskCopyImage(sectors: legacy) : legacy
                let broken = try HFSVolume(data: wrapped)
                let repaired = try XCTUnwrap(broken.repairingLegacyBlankImageMetadata())
                let expected = diskCopy ? Fixture.diskCopyImage(sectors: edited) : edited
                XCTAssertEqual(repaired, expected)
                XCTAssertEqual(broken.sectorData, legacy)
            }
            var unrelated = legacy
            unrelated.put32(2, at: 1116)
            XCTAssertNil(try HFSVolume(data: unrelated).repairingLegacyBlankImageMetadata())
        }
    }

    func testIndependentHFSWriterCanGrowNewAndRepairedImages() throws {
        let tools = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin"].first {
            FileManager.default.isExecutableFile(atPath: $0 + "/hmount")
        }
        guard let tools else { throw XCTSkip("Install hfsutils to validate independent HFS tree growth.") }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Compatibility-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("Compatibility test cleanup failed: \(error)") }
        }
        func run(_ tool: String, _ arguments: [String]) throws {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: tools + "/" + tool)
            process.arguments = arguments
            var environment = ProcessInfo.processInfo.environment
            environment["HOME"] = directory.path
            process.environment = environment
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            try process.run()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else {
                throw NSError(domain: "IndependentHFS", code: Int(process.terminationStatus),
                              userInfo: [NSLocalizedDescriptionKey: "\(tool): \(String(decoding: data, as: UTF8.self))"])
            }
        }
        for capacity in [HFSFloppyCapacity.doubleDensity800K, .highDensity1440K] {
            for repair in [false, true] {
                var image = try HFSVolume.blankFloppyImage(name: "Test", createdAt: date, capacity: capacity)
                if repair {
                    image.put32(0, at: 1098)
                    image.put32(0, at: 1102)
                    image.put32(1024, at: 1128)
                    image.put32(1024, at: 1132)
                    image = try XCTUnwrap(HFSVolume(data: image).repairingLegacyBlankImageMetadata())
                }
                image = try HFSVolume(data: image).renamingVolume("Renamed", modifiedAt: date)
                let withFile = try HFSVolume(data: HFSVolume(data: image).addingFiles([
                    HFSFileToImport(name: "Resized", dataFork: Data([1]), resourceFork: Data([2]))
                ], modifiedAt: date))
                let entry = try XCTUnwrap(withFile.entries.first { $0.name == "Resized" })
                let resource = Data(repeating: 0x5a, count: 2049)
                image = try withFile.resizingHFSResourceFork(id: entry.id, with: resource, modifiedAt: date)
                let file = directory.appendingPathComponent("Test.img")
                try image.write(to: file)
                try run("hmount", [file.path])
                let exported = directory.appendingPathComponent("\(UUID()).bin")
                try run("hcopy", ["-m", ":Resized", exported.path])
                let macBinary = try Data(contentsOf: exported)
                XCTAssertEqual(try Binary(bytes: macBinary).u32(87), UInt32(resource.count))
                XCTAssertEqual(macBinary.subdata(in: 256..<(256 + resource.count)), resource)
                for index in 0..<12 { try run("hmkdir", ["Folder \(index)"]) }
                try run("humount", [])
                let modified = try HFSVolume(data: Data(contentsOf: file))
                XCTAssertEqual(modified.volumeName, "Renamed")
                XCTAssertEqual(modified.entries.filter { $0.id != 2 }.count, 13)
                try modified.validateWriteAllocation()
            }
        }
    }

    func test800KImagesCreateEditAndSaveRawAndDiskCopy() throws {
        let raw = try HFSVolume.blankFloppyImage(name: "800K Disk", createdAt: date, capacity: .doubleDensity800K)
        XCTAssertEqual(raw.count, 819_200)
        let blank = try HFSVolume(data: raw)
        XCTAssertEqual(blank.totalAllocationBlocks, 1594)
        XCTAssertEqual(blank.freeAllocationBlocks, 1590)
        XCTAssertEqual(blank.allocationBlockSize, 512)
        XCTAssertEqual(raw.suffix(1024).prefix(512), raw[1024..<1536])
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-800K-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("800K test cleanup failed: \(error)") }
        }
        for diskCopy in [false, true] {
            let original = diskCopy ? Fixture.diskCopyImage(sectors: raw) : raw
            let source = directory.appendingPathComponent(diskCopy ? "Original.image" : "Original.img")
            let copy = directory.appendingPathComponent(diskCopy ? "Copy.image" : "Copy.img")
            try MediaIO.create(original, at: source)
            let volume = try HFSVolume(data: MediaIO.readImage(source))
            let folder = try HFSVolume(data: volume.addingFolder(name: "Folder", modifiedAt: date))
            let inserted = try HFSVolume(data: folder.addingFiles([
                HFSFileToImport(name: "Document", dataFork: Data("Data".utf8),
                                resourceFork: Data("Resource".utf8), finderInfo: Fixture.finderInfo,
                                createdAt: date, modifiedAt: date)
            ], to: 16, modifiedAt: date))
            let moved = try HFSVolume(data: inserted.changingItem(id: 17, name: "Renamed", parentID: 2, modifiedAt: date))
            let image = try moved.deletingItem(id: 16, modifiedAt: date)
            let edited = try HFSVolume(data: image)
            let file = try edited.entry(id: 17)
            XCTAssertEqual(file.name, "Renamed")
            XCTAssertEqual(file.finderInfo, Fixture.finderInfo)
            XCTAssertEqual(try edited.data(for: file), Data("Data".utf8))
            XCTAssertEqual(try edited.data(for: file, fork: .resource), Data("Resource".utf8))
            XCTAssertEqual(edited.imageFormat, volume.imageFormat)
            try edited.validateWriteAllocation()
            XCTAssertEqual(try MediaIO.readImage(source), original)
            try HFSImageSave.saveCopy(image, to: copy)
            XCTAssertEqual(try MediaIO.readImage(copy), image)
            try HFSImageSave.save(image, to: source, replacing: original)
            XCTAssertEqual(try MediaIO.readImage(source), image)
            XCTAssertEqual(try HFSVolume(data: MediaIO.readImage(source)).data(for: file, fork: .resource), Data("Resource".utf8))
        }
        let tagged = try HFSVolume(data: Fixture.diskCopyImage(sectors: raw, withTags: true))
        XCTAssertEqual(tagged.imageFormat, .diskCopy42)
        XCTAssertFalse(tagged.supportsForkReplacement)
        XCTAssertThrowsError(try tagged.addingFolder(name: "Refused"))
        var damagedTags = Fixture.diskCopyImage(sectors: raw, withTags: true)
        damagedTags[84 + raw.count + 12] ^= 1
        XCTAssertThrowsError(try HFSVolume(data: damagedTags))
        var damaged = Fixture.diskCopyImage(sectors: raw)
        damaged[84 + 2048] ^= 1
        XCTAssertThrowsError(try HFSVolume(data: damaged))
        let capacity = blank.freeAllocationBlocks * blank.allocationBlockSize
        let full = try HFSVolume(data: blank.addingFiles([
            HFSFileToImport(name: "Full", dataFork: Data(repeating: 1, count: capacity))
        ], modifiedAt: date))
        XCTAssertEqual(full.freeAllocationBlocks, 0)
        XCTAssertThrowsError(try blank.addingFiles([
            HFSFileToImport(name: "Too Big", dataFork: Data(repeating: 1, count: capacity + 1))
        ], modifiedAt: date))
    }

    func testMultipleDeleteRemovesSubtreesAndRefusesLockedBatch() throws {
        let raw = try sourceImage()
        for diskCopy in [false, true] {
            let source = diskCopy ? Fixture.diskCopyImage(sectors: raw) : raw
            let original = try HFSVolume(data: source)
            let result = try HFSVolume(data: original.deletingItems(ids: [17, 18, 16], modifiedAt: date))
            XCTAssertEqual(result.entries.map(\.id), [2])
            XCTAssertEqual(result.imageFormat, original.imageFormat)
            try result.validateWriteAllocation()
            XCTAssertEqual(original.sectorData, raw)
            XCTAssertThrowsError(try original.deletingItems(ids: []))
            XCTAssertThrowsError(try original.deletingItems(ids: [16, 16]))
            XCTAssertThrowsError(try original.deletingItems(ids: [16, 2]))
            XCTAssertThrowsError(try original.deletingItems(ids: [16, 999]))
            let locked = try HFSVolume(data: original.addingFiles([
                HFSFileToImport(name: "Locked", dataFork: Data([1]), locked: true)
            ], to: 17))
            XCTAssertThrowsError(try locked.deletingItems(ids: [16, 17]))
            XCTAssertEqual(try locked.data(for: locked.entry(id: 16)), Fixture.dataFork)
        }
    }

    func testCopyMultipleItemsPreservesForksLocksAndFolderHierarchy() throws {
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Disk", createdAt: date))
        let folder = try HFSVolume(data: blank.addingFolder(name: "Folder", modifiedAt: date))
        let source = try HFSVolume(data: folder.addingFiles([
            HFSFileToImport(name: "Locked", dataFork: Data([1]), resourceFork: Data([2]),
                            finderInfo: Fixture.finderInfo, createdAt: date, modifiedAt: date, locked: true)
        ], to: 16, modifiedAt: date))
        let items = try source.copiedItems(ids: [16, 17])
        XCTAssertEqual(items.count, 1)
        let copied = try HFSVolume(data: source.addingCopiedItems(items, to: 2))
        let newFolder = try XCTUnwrap(copied.entries.first { $0.name == "Folder copy" })
        let newFile = try XCTUnwrap(copied.entries.first { $0.parentID == newFolder.id })
        XCTAssertEqual(try copied.data(for: newFile), Data([1]))
        XCTAssertEqual(try copied.data(for: newFile, fork: .resource), Data([2]))
        XCTAssertEqual(newFile.finderInfo, Fixture.finderInfo)
        XCTAssertTrue(newFile.isLocked)
        XCTAssertEqual(newFolder.modifiedAt, try source.entry(id: 16).modifiedAt)
        let twice = try HFSVolume(data: copied.addingCopiedItems(items, to: 2))
        XCTAssertNotNil(twice.entries.first { $0.name == "Folder copy 2" })
        XCTAssertEqual(source.entries.count, 3)
        try twice.validateWriteAllocation()
        XCTAssertThrowsError(try source.copiedItems(ids: [2]))
        XCTAssertThrowsError(try source.copiedItems(ids: [17, 17]))
    }

    func testDeleteFileAndNestedFolderPreservesSurvivorsAndContainer() throws {
        let raw = try sourceImage()
        for diskCopy in [false, true] {
            let source = diskCopy ? Fixture.diskCopyImage(sectors: raw) : raw
            let original = try HFSVolume(data: source)
            let nested = try HFSVolume(data: original.addingFolder(name: "Nested", to: 17, modifiedAt: date))
            let populated = try HFSVolume(data: nested.addingFiles([
                HFSFileToImport(name: "Remove", dataFork: Data(repeating: 1, count: 1200),
                                resourceFork: Data(repeating: 2, count: 800), createdAt: date, modifiedAt: date)
            ], to: 32, modifiedAt: date))
            let fileDeleted = try HFSVolume(data: populated.deletingItem(id: 33, modifiedAt: date))
            XCTAssertThrowsError(try fileDeleted.entry(id: 33))
            XCTAssertGreaterThanOrEqual(fileDeleted.freeAllocationBlocks, populated.freeAllocationBlocks + 5)
            let deleted = try HFSVolume(data: fileDeleted.deletingItem(id: 17, modifiedAt: date))
            XCTAssertThrowsError(try deleted.entry(id: 17))
            XCTAssertThrowsError(try deleted.entry(id: 18))
            XCTAssertThrowsError(try deleted.entry(id: 32))
            let survivor = try deleted.entry(id: 16)
            XCTAssertEqual(survivor.finderInfo, try original.entry(id: 16).finderInfo)
            XCTAssertEqual(try deleted.data(for: survivor), Fixture.dataFork)
            XCTAssertEqual(try deleted.data(for: survivor, fork: .resource), Fixture.resourceFork)
            XCTAssertEqual(deleted.imageFormat, original.imageFormat)
            XCTAssertEqual(try Binary(bytes: deleted.sectorData).u16(1036), 1)
            XCTAssertEqual(try Binary(bytes: deleted.sectorData).u16(1106), 0)
            XCTAssertEqual(try Binary(bytes: deleted.sectorData).u32(1108), 1)
            XCTAssertEqual(try Binary(bytes: deleted.sectorData).u32(1112), 0)
            try deleted.validateWriteAllocation()
            XCTAssertEqual(original.sectorData, raw)
        }
    }

    func testDeleteReclaimsFragmentedBothForksAndRejectsUnsafeRequests() throws {
        let source = try fragmentedImage()
        let original = try HFSVolume(data: source)
        let fork = Data(repeating: 0x55, count: 8 * 512)
        let populated = try HFSVolume(data: original.addingFiles([
            HFSFileToImport(name: "Fragmented", dataFork: fork, resourceFork: fork)
        ], to: 17, modifiedAt: date))
        XCTAssertNotNil(populated.overflow[ExtentKey(id: 32, resource: false, start: 3)])
        XCTAssertNotNil(populated.overflow[ExtentKey(id: 32, resource: true, start: 3)])
        let deleted = try HFSVolume(data: populated.deletingItem(id: 32, modifiedAt: date))
        XCTAssertFalse(deleted.overflow.keys.contains { $0.id == 32 })
        XCTAssertGreaterThanOrEqual(deleted.freeAllocationBlocks, populated.freeAllocationBlocks + 16)
        try deleted.validateWriteAllocation()
        XCTAssertThrowsError(try populated.deletingItem(id: 2))
        XCTAssertThrowsError(try populated.deletingItem(id: 9999))
        let locked = try HFSVolume(data: original.addingFiles([
            HFSFileToImport(name: "Locked", dataFork: Data([1]), locked: true)
        ], to: 17))
        XCTAssertThrowsError(try locked.deletingItem(id: 32))
        XCTAssertThrowsError(try locked.deletingItem(id: 17))
        let tagged = try HFSVolume(data: Fixture.diskCopyImage(sectors: source, withTags: true))
        XCTAssertThrowsError(try tagged.deletingItem(id: 16))
        for attributes: UInt16 in [0, 0x0180, 0x8100] {
            var dirty = source
            dirty.put16(attributes, at: 1034)
            XCTAssertThrowsError(try HFSVolume(data: dirty).deletingItem(id: 16))
        }
        XCTAssertEqual(original.sectorData, source)
    }

    func testDeletionRemainsStagedUntilSaveOrSaveAs() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Delete-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("Delete test cleanup failed: \(error)") }
        }
        for diskCopy in [false, true] {
            let raw = try sourceImage()
            let original = diskCopy ? Fixture.diskCopyImage(sectors: raw) : raw
            let source = directory.appendingPathComponent(diskCopy ? "Original.image" : "Original.img")
            let copy = directory.appendingPathComponent(diskCopy ? "Copy.image" : "Copy.img")
            try MediaIO.create(original, at: source)
            let edited = try HFSVolume(data: original).deletingItem(id: 17, modifiedAt: date)
            XCTAssertEqual(try MediaIO.readImage(source), original)
            try HFSImageSave.saveCopy(edited, to: copy)
            XCTAssertEqual(try MediaIO.readImage(source), original)
            XCTAssertThrowsError(try HFSVolume(data: MediaIO.readImage(copy)).entry(id: 17))
            try HFSImageSave.save(edited, to: source, replacing: original)
            XCTAssertThrowsError(try HFSVolume(data: MediaIO.readImage(source)).entry(id: 18))
        }
    }

    func testNewFoldersAcceptImportsAndMovesAndPreserveExistingContent() throws {
        let original = try sourceImage()
        for diskCopy in [false, true] {
            let source = diskCopy ? Fixture.diskCopyImage(sectors: original) : original
            let volume = try HFSVolume(data: source)
            let created = try HFSVolume(data: volume.addingFolder(name: "New Folder", modifiedAt: date))
            let folder = try created.entry(id: 32)
            XCTAssertTrue(folder.isDirectory)
            XCTAssertEqual(folder.parentID, 2)
            XCTAssertEqual(folder.createdAt, date)
            XCTAssertEqual(try Binary(bytes: created.sectorData).u32(1054), 33)
            XCTAssertEqual(try Binary(bytes: created.sectorData).u16(1106), 2)
            XCTAssertEqual(try Binary(bytes: created.sectorData).u32(1112), 2)
            let nested = try HFSVolume(data: created.addingFolder(name: "Nested", to: 32, modifiedAt: date))
            let moved = try HFSVolume(data: nested.changingItem(id: 16, parentID: 33, modifiedAt: date))
            let imported = try HFSVolume(data: moved.addingFiles([
                HFSFileToImport(name: "Desktop File", dataFork: Data([1, 2]), resourceFork: Data([3]),
                                createdAt: date, modifiedAt: date)
            ], to: 33, modifiedAt: date))
            XCTAssertEqual(try imported.entry(id: 34).parentID, 33)
            XCTAssertEqual(try imported.data(for: imported.entry(id: 34), fork: .resource), Data([3]))
            XCTAssertEqual(try imported.data(for: imported.entry(id: 16)), Fixture.dataFork)
            XCTAssertEqual(try imported.data(for: imported.entry(id: 16), fork: .resource), Fixture.resourceFork)
            XCTAssertEqual(imported.imageFormat, volume.imageFormat)
            try imported.validateWriteAllocation()
            XCTAssertEqual(volume.sectorData, original)
        }
    }

    func testFolderCreationOnBlankImageAndInvalidRequests() throws {
        let blank = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Blank", createdAt: date))
        let folder = try HFSVolume(data: blank.addingFolder(name: "Empty", modifiedAt: date))
        XCTAssertEqual(folder.entries.count, 2)
        XCTAssertThrowsError(try folder.addingFolder(name: "empty"))
        XCTAssertThrowsError(try folder.addingFolder(name: "Bad:Name"))
        XCTAssertThrowsError(try folder.addingFolder(name: String(repeating: "A", count: 32)))
        let volume = try HFSVolume(data: sourceImage())
        XCTAssertThrowsError(try volume.addingFolder(name: "New", to: 16))
        XCTAssertThrowsError(try volume.addingFolder(name: "folder"))
        let tagged = try HFSVolume(data: Fixture.diskCopyImage(sectors: sourceImage(), withTags: true))
        XCTAssertThrowsError(try tagged.addingFolder(name: "New"))
    }

    func testRenameAndMovePreserveIDsForksThreadsAndContainer() throws {
        let raw = try sourceImage()
        for diskCopy in [false, true] {
            let source = diskCopy ? Fixture.diskCopyImage(sectors: raw) : raw
            let volume = try HFSVolume(data: source)
            let original = try volume.entry(id: 16)
            let renamedData = try volume.changingItem(id: 16, name: "read me", modifiedAt: date)
            let renamed = try HFSVolume(data: renamedData)
            XCTAssertEqual(try renamed.entry(id: 16).name, "read me")
            let movedData = try renamed.changingItem(id: 16, name: "Much Longer File Name", parentID: 17, modifiedAt: date)
            let moved = try HFSVolume(data: movedData)
            let entry = try moved.entry(id: 16)
            XCTAssertEqual(entry.name, "Much Longer File Name")
            XCTAssertEqual(entry.parentID, 17)
            XCTAssertEqual(entry.finderInfo, original.finderInfo)
            XCTAssertEqual(try moved.data(for: entry), try volume.data(for: original))
            XCTAssertEqual(try moved.data(for: entry, fork: .resource), try volume.data(for: original, fork: .resource))
            XCTAssertEqual(movedData.count, source.count)
            XCTAssertEqual(moved.imageFormat, volume.imageFormat)
            XCTAssertEqual(try Binary(bytes: moved.sectorData).u16(1036), 0)
            let renamedFolder = try HFSVolume(data: moved.changingItem(id: 17, name: "Renamed Folder", modifiedAt: date))
            XCTAssertEqual(try renamedFolder.entry(id: 17).name, "Renamed Folder")
            let extended = try HFSVolume(data: renamedFolder.addingFiles([
                HFSFileToImport(name: "Thread Check", dataFork: Data(), createdAt: date, modifiedAt: date)
            ], to: 17, modifiedAt: date))
            XCTAssertEqual(extended.entries.filter { $0.parentID == 17 }.count, 3)
            let back = try HFSVolume(data: renamedFolder.changingItem(id: 16, parentID: 2, modifiedAt: date))
            XCTAssertEqual(try back.entry(id: 16).parentID, 2)
            XCTAssertEqual(try Binary(bytes: back.sectorData).u16(1036), 1)
            XCTAssertEqual(volume.sectorData, raw)
        }
    }

    func testItemEditsRefuseCollisionsCyclesLockedFilesAndRoot() throws {
        let volume = try HFSVolume(data: sourceImage())
        XCTAssertThrowsError(try volume.changingItem(id: 16, name: "folder"))
        XCTAssertThrowsError(try volume.changingItem(id: 16, name: "Caf\u{00e9}/Test", parentID: 17))
        XCTAssertThrowsError(try volume.changingItem(id: 17, parentID: 17))
        XCTAssertThrowsError(try volume.changingItem(id: 2, name: "Other"))
        XCTAssertThrowsError(try volume.changingItem(id: 18, parentID: 16))
        XCTAssertThrowsError(try volume.changingItem(id: 16, name: "Bad:Name"))
        let locked = try HFSVolume(data: volume.addingFiles([
            HFSFileToImport(name: "Locked", dataFork: Data(), locked: true)
        ]))
        XCTAssertThrowsError(try locked.changingItem(id: 32, name: "Unlocked"))
        var nestedSource = volume.sectorData
        let template = try catalog(volume)
        var rows = try BTree(data: template).records.map(\.bytes)
        let index = try XCTUnwrap(rows.firstIndex {
            let r = Binary(bytes: $0)
            let body = (Int(try r.u8(0)) + 2) & ~1
            return try r.u8(body) == 2 && r.u32(body + 20) == 18
        })
        rows[index] = Fixture.directory(id: 18, parent: 17, name: "Nested")
        rows.append(Fixture.thread(id: 18, parent: 17, name: "Nested"))
        let tree = try HFSBTreeWriter.build(rows, kind: .catalog, template: template, blockSize: 512)
        XCTAssertEqual(tree.count, template.count)
        store(tree, extents: volume.catalogExtents, into: &nestedSource)
        // Free the original two-byte file's block after converting it to a folder.
        nestedSource[1536 + 8 / 8] &= ~UInt8(0x80 >> (8 % 8))
        nestedSource.put16(UInt16(volume.freeAllocationBlocks + 1), at: 1058)
        nestedSource.put32(1, at: 1108)
        nestedSource.put32(2, at: 1112)
        let nested = try HFSVolume(data: nestedSource)
        XCTAssertThrowsError(try nested.changingItem(id: 17, parentID: 18))
        let moved = try HFSVolume(data: nested.changingItem(id: 18, parentID: 2, modifiedAt: date))
        XCTAssertEqual(try moved.entry(id: 18).parentID, 2)
        XCTAssertEqual(try Binary(bytes: moved.sectorData).u16(1106), 2)
    }

    func testExportItemPreservesLargeResourceForkAndFolderSubtree() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-ItemExport-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Item export cleanup failed: \(error)") }
        }
        let volume = try HFSVolume(data: sourceImage())
        let resource = Data(repeating: 0x55, count: 363_104)
        let edited = try HFSVolume(data: volume.addingFiles([
            HFSFileToImport(name: "Application", dataFork: Data([1, 2]), resourceFork: resource,
                            finderInfo: Fixture.finderInfo, createdAt: date, modifiedAt: date)
        ], to: 17, modifiedAt: date))
        let output = root.appendingPathComponent("Application")
        try HFSExport.exportItem(edited, id: 32, to: output)
        let imported = try XCTUnwrap(HFSImport.readFiles([output]).first)
        XCTAssertEqual(imported.resourceFork, resource)
        XCTAssertEqual(imported.finderInfo, Fixture.finderInfo)
        XCTAssertEqual(imported.dataFork, Data([1, 2]))
        XCTAssertThrowsError(try HFSExport.exportItem(edited, id: 32, to: output))
        let folder = root.appendingPathComponent("Folder")
        try HFSExport.exportItem(edited, id: 17, to: folder)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: folder.path)), ["Application", "Caf\u{00e9}:Test"])
        XCTAssertEqual(try HFSImport.readFiles([folder.appendingPathComponent("Application")]).first?.resourceFork, resource)
        XCTAssertEqual(try MediaIO.readFile(folder.appendingPathComponent("Caf\u{00e9}:Test")), Data("OK".utf8))
    }

    func testBlankFloppyCanBeSavedReopenedAndPopulated() throws {
        let image = try HFSVolume.blankFloppyImage(name: "Blank Disk", createdAt: date)
        XCTAssertEqual(image.count, 1_474_560)
        let volume = try HFSVolume(data: image)
        XCTAssertEqual(volume.volumeName, "Blank Disk")
        XCTAssertEqual(volume.entries.count, 1)
        XCTAssertEqual(volume.freeAllocationBlocks, 2870)
        XCTAssertTrue(volume.cleanlyUnmounted)
        try volume.validateWriteAllocation()
        let file = HFSFileToImport(name: "Hello", dataFork: Data("Data".utf8),
                                   resourceFork: Data("Resource".utf8), createdAt: date, modifiedAt: date)
        let populated = try HFSVolume(data: volume.addingFiles([file], modifiedAt: date))
        let entry = try populated.entry(id: 16)
        XCTAssertEqual(try populated.data(for: entry), file.dataFork)
        XCTAssertEqual(try populated.data(for: entry, fork: .resource), file.resourceFork)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Blank-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Private blank-image test cleanup failed: \(error)") }
        }
        let destination = root.appendingPathComponent("Blank.img")
        try MediaIO.create(image, at: destination)
        XCTAssertEqual(try MediaIO.readImage(destination), image)
        XCTAssertThrowsError(try MediaIO.create(image, at: destination))
    }

    func testBlankFloppyRejectsInvalidVolumeNames() throws {
        for name in ["", String(repeating: "A", count: 28), "Invalid:Name", "Emoji\u{1f600}"] {
            XCTAssertThrowsError(try HFSVolume.blankFloppyImage(name: name), name)
        }
        XCTAssertEqual(try HFSVolume(data: HFSVolume.blankFloppyImage(name: String(repeating: "A", count: 27))).volumeName.count, 27)
        XCTAssertThrowsError(try HFSVolume.blankFloppyImage(name: "Disk", createdAt: Date(timeIntervalSince1970: .nan)))
    }

    func testStagedEditsSaveExistingImageAndSaveAsWithoutEarlyWrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Save-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Private image-save cleanup failed: \(error)") }
        }
        for diskCopy in [false, true] {
            let blank = try HFSVolume.blankFloppyImage(name: "Save Test", createdAt: date)
            let original = diskCopy ? Fixture.diskCopyImage(sectors: blank) : blank
            let source = root.appendingPathComponent(diskCopy ? "Original.image" : "Original.img")
            let copyURL = root.appendingPathComponent(diskCopy ? "Copy.image" : "Copy.img")
            try MediaIO.create(original, at: source)
            let attribute = Data("image attribute".utf8)
            XCTAssertEqual(attribute.withUnsafeBytes {
                setxattr(source.path, "com.macfloppy.test", $0.baseAddress, attribute.count, 0, XATTR_NOFOLLOW)
            }, 0)
            let first = HFSFileToImport(name: "First", dataFork: Data("one".utf8),
                                        resourceFork: Data("fork".utf8), createdAt: date, modifiedAt: date)
            let second = HFSFileToImport(name: "Second", dataFork: Data("two".utf8),
                                         createdAt: date, modifiedAt: date)
            let editedOnce = try HFSVolume(data: original).addingFiles([first], modifiedAt: date)
            let editedTwice = try HFSVolume(data: editedOnce).addingFiles([second], modifiedAt: date)
            XCTAssertEqual(try MediaIO.readImage(source), original)
            try HFSImageSave.saveCopy(editedTwice, to: copyURL)
            XCTAssertEqual(try MediaIO.readImage(source), original)
            XCTAssertEqual(try MediaIO.readImage(copyURL), editedTwice)
            XCTAssertThrowsError(try HFSImageSave.saveCopy(editedTwice, to: source))
            try HFSImageSave.save(editedTwice, to: source, replacing: original)
            XCTAssertEqual(try MediaIO.readImage(source), editedTwice)
            var preservedAttribute = Data(count: attribute.count)
            XCTAssertEqual(preservedAttribute.withUnsafeMutableBytes {
                getxattr(source.path, "com.macfloppy.test", $0.baseAddress, attribute.count, 0, XATTR_NOFOLLOW)
            }, attribute.count)
            XCTAssertEqual(preservedAttribute, attribute)
            let saved = try HFSVolume(data: MediaIO.readImage(source))
            XCTAssertEqual(try saved.data(for: saved.entry(id: 16), fork: .resource), first.resourceFork)
            XCTAssertEqual(try saved.data(for: saved.entry(id: 17)), second.dataFork)
            let third = try saved.addingFiles([HFSFileToImport(name: "Third", dataFork: Data())])
            try HFSImageSave.save(third, to: source, replacing: editedTwice)
            XCTAssertEqual(try MediaIO.readImage(source), third)
        }
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains { $0.hasPrefix(".MacFloppy-Save-") })
    }

    func testSaveRefusesChangedImageSymlinkAndInvalidEdits() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Save-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Private image-save cleanup failed: \(error)") }
        }
        let original = try HFSVolume.blankFloppyImage(name: "Original", createdAt: date)
        let changed = try HFSVolume.blankFloppyImage(name: "External", createdAt: date)
        let source = root.appendingPathComponent("Source.img")
        try MediaIO.create(changed, at: source)
        XCTAssertThrowsError(try HFSImageSave.save(original, to: source, replacing: original))
        XCTAssertEqual(try MediaIO.readImage(source), changed)
        XCTAssertThrowsError(try HFSImageSave.save(Data([1]), to: source, replacing: changed))
        let link = root.appendingPathComponent("Link.img")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: source)
        XCTAssertThrowsError(try HFSImageSave.save(original, to: link, replacing: changed))
        XCTAssertEqual(try MediaIO.readImage(source), changed)
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: root.path)
            .contains { $0.hasPrefix(".MacFloppy-Save-") })
    }

    func testAddBothForksMetadataAndDatesWithoutChangingExistingFiles() throws {
        let source = try sourceImage()
        let volume = try HFSVolume(data: source)
        let info = Data("APPLDEMO".utf8) + Data((0..<24).map(UInt8.init))
        let file = HFSFileToImport(name: "New App", dataFork: Data("EXEC".utf8),
                                   resourceFork: Data(repeating: 0x5a, count: 363_104), finderInfo: info,
                                   createdAt: date, modifiedAt: date)
        let result = try volume.addingFiles([file], modifiedAt: date)
        let copy = try HFSVolume(data: result)
        let imported = try copy.entry(id: 32)
        XCTAssertEqual(result.count, source.count)
        XCTAssertEqual(volume.sectorData, source)
        XCTAssertEqual(imported.name, "New App")
        XCTAssertEqual(imported.finderInfo, info)
        XCTAssertEqual(imported.createdAt, date)
        XCTAssertEqual(imported.modifiedAt, date)
        XCTAssertEqual(try copy.data(for: imported), file.dataFork)
        XCTAssertEqual(try copy.data(for: imported, fork: .resource), file.resourceFork)
        for original in volume.entries where !original.isDirectory {
            XCTAssertEqual(try copy.data(for: copy.entry(id: original.id)), try volume.data(for: original))
            XCTAssertEqual(try copy.data(for: copy.entry(id: original.id), fork: .resource),
                           try volume.data(for: original, fork: .resource))
        }
        XCTAssertEqual(try Binary(bytes: result).u32(1054), 33)
        XCTAssertEqual(try Binary(bytes: result).u16(1036), 2)
        XCTAssertEqual(try Binary(bytes: result).u32(1108), 3)
        XCTAssertEqual(result.subdata(in: 1024..<1536),
                       result.subdata(in: (result.count - 1024)..<(result.count - 512)))
        try copy.validateWriteAllocation()
    }

    func testCatalogGrowsThroughMultipleIndexLevelsInExistingFolder() throws {
        let volume = try HFSVolume(data: sourceImage())
        let files = (0..<300).reversed().map {
            HFSFileToImport(name: String(format: "Document %03d", $0), dataFork: Data(),
                            createdAt: date, modifiedAt: date)
        }
        let result = try volume.addingFiles(files, to: 17, modifiedAt: date)
        let copy = try HFSVolume(data: result)
        XCTAssertEqual(copy.entries.filter { $0.parentID == 17 }.count, 301)
        XCTAssertEqual(try Binary(bytes: result).u16(1036), 1)
        let tree = try catalog(copy)
        XCTAssertGreaterThanOrEqual(try Binary(bytes: tree).u16(14), 3)
        try HFSBTreeWriter.validate(tree, kind: .catalog)
        XCTAssertEqual(copy.entries.filter { $0.name.hasPrefix("Document ") }.count, 300)
    }

    func testFragmentedForkUsesOverflowRecords() throws {
        let volume = try HFSVolume(data: fragmentedImage())
        let bytes = Data((0..<(8 * 512)).map { UInt8($0 % 251) })
        let result = try volume.addingFiles([HFSFileToImport(name: "Fragmented", dataFork: bytes,
                                                           createdAt: date, modifiedAt: date)], modifiedAt: date)
        let copy = try HFSVolume(data: result)
        let file = try copy.entry(id: 32)
        XCTAssertEqual(file.dataExtents.count, 3)
        XCTAssertNotNil(copy.overflow[ExtentKey(id: 32, resource: false, start: 3)])
        XCTAssertEqual(try copy.data(for: file), bytes)
        try copy.validateWriteAllocation()
    }

    func testExactRemainingCapacityFitsAndOneMoreByteFails() throws {
        let volume = try HFSVolume(data: sourceImage())
        let capacity = volume.freeAllocationBlocks * volume.allocationBlockSize
        let bytes = Data(repeating: 0x39, count: capacity)
        let file = HFSFileToImport(name: "Full", dataFork: bytes, createdAt: date, modifiedAt: date)
        let copy = try HFSVolume(data: volume.addingFiles([file], modifiedAt: date))
        XCTAssertEqual(copy.freeAllocationBlocks, 0)
        XCTAssertEqual(try copy.data(for: copy.entry(id: 32)), bytes)
        XCTAssertThrowsError(try volume.addingFiles([
            HFSFileToImport(name: "Too Big", dataFork: bytes + Data([1]), createdAt: date, modifiedAt: date)
        ]))
    }

    func testCollisionInvalidNamesAndUnsupportedMetadataRefuseWholeBatch() throws {
        let source = try sourceImage()
        let volume = try HFSVolume(data: source)
        for name in ["read me", "Bad:Name", String(repeating: "a", count: 32), "Emoji\u{1f600}", "Bad\0Name"] {
            XCTAssertThrowsError(try volume.addingFiles([
                HFSFileToImport(name: "First", dataFork: Data([1])),
                HFSFileToImport(name: name, dataFork: Data([2]))
            ]), name)
        }
        XCTAssertThrowsError(try volume.addingFiles([
            HFSFileToImport(name: "Note One", dataFork: Data()),
            HFSFileToImport(name: "note\u{00a0}one", dataFork: Data())
        ]))
        XCTAssertThrowsError(try volume.addingFiles([
            HFSFileToImport(name: "Bad Metadata", dataFork: Data(), finderInfo: Data([0]))
        ]))
        XCTAssertThrowsError(try volume.addingFiles([
            HFSFileToImport(name: "Bad Date", dataFork: Data(), createdAt: Date(timeIntervalSince1970: .nan))
        ]))
        XCTAssertThrowsError(try volume.addingFiles([], to: 2))
        XCTAssertThrowsError(try volume.addingFiles([HFSFileToImport(name: "File", dataFork: Data())], to: 16))
        XCTAssertEqual(volume.sectorData, source)
    }

    func testDiskCopyChecksumsTagsAndWriteProtection() throws {
        let source = try sourceImage()
        let file = HFSFileToImport(name: "New", dataFork: Data([1]), createdAt: date, modifiedAt: date)
        let container = Fixture.diskCopyImage(sectors: source)
        let result = try HFSVolume(data: container).addingFiles([file], modifiedAt: date)
        let copy = try HFSVolume(data: result)
        XCTAssertEqual(copy.imageFormat, .diskCopy42)
        XCTAssertEqual(result.count, container.count)
        XCTAssertEqual(result.prefix(72), container.prefix(72))
        XCTAssertEqual(try copy.data(for: copy.entry(id: 32)), file.dataFork)
        XCTAssertThrowsError(try HFSVolume(data: Fixture.diskCopyImage(sectors: source, withTags: true)).addingFiles([file]))
        for attributes: UInt16 in [0, 0x0180, 0x8100] {
            var locked = source
            locked.put16(attributes, at: 1034)
            XCTAssertThrowsError(try HFSVolume(data: locked).addingFiles([file]))
        }
        let lockedCopy = try HFSVolume(data: HFSVolume(data: source).addingFiles([
            HFSFileToImport(name: "Locked", dataFork: Data([1]), createdAt: date, modifiedAt: date, locked: true)
        ]))
        XCTAssertThrowsError(try lockedCopy.replacingFork(id: 32, fork: .data, with: Data([2])))
    }

    func testBadIndexIsRejectedEvenThoughLeafReaderAcceptsIt() throws {
        var source = try sourceImage()
        let original = try HFSVolume(data: source)
        let tree = try catalog(original)
        let root = Int(try Binary(bytes: tree).u32(16))
        let base = root * 512
        let records = Int(try Binary(bytes: tree).u16(base + 10))
        let end = Int(try Binary(bytes: tree).u16(base + 510 - records * 2))
        var shifted = tree
        shifted.replaceSubrange((base + 16)..<(base + end + 2),
                                with: tree.subdata(in: (base + 14)..<(base + end)))
        for index in 0...records {
            let offset = base + 510 - index * 2
            shifted.put16(try Binary(bytes: tree).u16(offset) + 2, at: offset)
        }
        XCTAssertEqual(try BTree(data: shifted).records.map(\.bytes), try BTree(data: tree).records.map(\.bytes))
        XCTAssertThrowsError(try HFSBTreeWriter.validate(shifted, kind: .catalog))
        var corrupted = tree
        corrupted.put32(0, at: root * 512 + 14 + 38)
        store(corrupted, extents: original.catalogExtents, into: &source)
        let volume = try HFSVolume(data: source)
        XCTAssertThrowsError(try volume.addingFiles([HFSFileToImport(name: "No Write", dataFork: Data())]))
    }

    func testIncorrectDirectoryThreadIsRejectedBeforeInsertion() throws {
        var source = try sourceImage()
        let volume = try HFSVolume(data: source)
        var tree = try catalog(volume)
        for record in try BTree(data: tree).records {
            let reader = Binary(bytes: record.bytes)
            let body = (Int(try reader.u8(0)) + 2) & ~1
            if try reader.u8(body) == 3, try reader.u32(2) == 17 {
                tree.put32(1, at: record.offset + body + 10)
            }
        }
        store(tree, extents: volume.catalogExtents, into: &source)
        XCTAssertThrowsError(try HFSVolume(data: source).addingFiles([
            HFSFileToImport(name: "No Write", dataFork: Data())
        ]))
    }

    func testAllocationMapContinuationAndIndexCorruptionAreChecked() throws {
        let template = Fixture.header(nodes: 2, records: 0, last: 0)
        let rows = (0..<8000).map {
            Fixture.file(id: UInt32($0 + 16), parent: 2, name: String(format: "File %05d", $0),
                         bytes: 0, blocks: [5], resource: false)
        }
        let tree = try HFSBTreeWriter.build(rows, kind: .catalog, template: template, blockSize: 512)
        XCTAssertGreaterThan(try Binary(bytes: tree).u32(36), 2048)
        XCTAssertGreaterThan(try Binary(bytes: tree).u32(0), 0)
        try HFSBTreeWriter.validate(tree, kind: .catalog)
        var corrupted = tree
        corrupted[248] &= 0x7f
        XCTAssertThrowsError(try HFSBTreeWriter.validate(corrupted, kind: .catalog))
        var invalidMap = tree
        let map = Int(try Binary(bytes: tree).u32(0))
        invalidMap[map * 512 + 9] = 1
        XCTAssertThrowsError(try HFSBTreeWriter.validate(invalidMap, kind: .catalog))
    }

    func testFileThreadMustMatchItsOwnerAndCatalogFlag() throws {
        var source = try sourceImage()
        let volume = try HFSVolume(data: source)
        let template = try catalog(volume)
        var rows = try BTree(data: template).records.map(\.bytes)
        let fileIndex = try XCTUnwrap(rows.firstIndex {
            let reader = Binary(bytes: $0)
            let body = (Int(try reader.u8(0)) + 2) & ~1
            return try reader.u8(body) == 2 && reader.u32(body + 20) == 16
        })
        let body = (Int(rows[fileIndex][0]) + 2) & ~1
        rows[fileIndex][body + 2] |= 2
        let missingThread = try HFSBTreeWriter.build(rows, kind: .catalog, template: template, blockSize: 512)
        store(missingThread, extents: volume.catalogExtents, into: &source)
        let file = HFSFileToImport(name: "New", dataFork: Data(), createdAt: date, modifiedAt: date)
        XCTAssertThrowsError(try HFSVolume(data: source).addingFiles([file], modifiedAt: date))

        let owner = try volume.entry(id: 16)
        var thread = Fixture.thread(id: owner.id, parent: owner.parentID, name: owner.name)
        thread[8] = 4
        let valid = try HFSBTreeWriter.build(rows + [thread], kind: .catalog, template: template, blockSize: 512)
        XCTAssertEqual(valid.count, template.count)
        store(valid, extents: volume.catalogExtents, into: &source)
        let movedWithThread = try HFSVolume(data: HFSVolume(data: source).changingItem(
            id: 16, name: "Threaded File", parentID: 17, modifiedAt: date))
        XCTAssertEqual(try movedWithThread.entry(id: 16).parentID, 17)
        XCTAssertNoThrow(try movedWithThread.addingFiles([file], modifiedAt: date))
        let copy = try HFSVolume(data: HFSVolume(data: source).addingFiles([file], modifiedAt: date))
        XCTAssertEqual(try copy.entry(id: 32).name, file.name)

        rows[fileIndex][body + 2] &= ~UInt8(2)
        let unexpectedThread = try HFSBTreeWriter.build(rows + [thread], kind: .catalog,
                                                       template: template, blockSize: 512)
        store(unexpectedThread, extents: volume.catalogExtents, into: &source)
        XCTAssertThrowsError(try HFSVolume(data: source).addingFiles([file], modifiedAt: date))
    }

    func testNativeNameCompositionAndHFSCaseFolding() throws {
        XCTAssertEqual(try HFSName("Cafe\u{0301}").bytes, try HFSName("Caf\u{00e9}").bytes)
        XCTAssertEqual(try HFSName("\u{00c4}").sortKey, try HFSName("\u{00e4}").sortKey)
        XCTAssertNotEqual(try HFSName("Cafe").sortKey, try HFSName("Caf\u{00e9}").sortKey)
    }

    func testNativeImportPersistsLargeForkMetadataAndNeverOverwrites() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Import-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Private import test cleanup failed: \(error)") }
        }
        let native = root.appendingPathComponent("Caf\u{00e9}:Notes")
        let bytes = Data("Native data fork".utf8)
        try MediaIO.create(bytes, at: native)
        let resource = Data(repeating: 0x51, count: 363_104)
        let info = Data("TEXTDEMO".utf8) + Data(repeating: 0, count: 24)
        for (name, data) in [("com.apple.ResourceFork", resource), ("com.apple.FinderInfo", info)] {
            let result = data.withUnsafeBytes { setxattr(native.path, name, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW) }
            XCTAssertEqual(result, 0, name)
        }
        try FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: native.path)
        let imported = try XCTUnwrap(HFSImport.readFiles([native]).first)
        XCTAssertEqual(imported.name, "Caf\u{00e9}/Notes")
        XCTAssertEqual(imported.dataFork, bytes)
        XCTAssertEqual(imported.resourceFork, resource)
        XCTAssertEqual(imported.finderInfo, info)
        XCTAssertEqual(imported.modifiedAt, date)
        let original = try sourceImage()
        let inputImage = root.appendingPathComponent("Original.img")
        try MediaIO.create(original, at: inputImage)
        let output = root.appendingPathComponent("Modified.img")
        let volume = try HFSVolume(data: original)
        let copy = try HFSImport.addFiles([native], to: volume, directoryID: 17, savingTo: output)
        let added = try copy.entry(id: 32)
        XCTAssertEqual(added.parentID, 17)
        XCTAssertEqual(try copy.data(for: added, fork: .resource), resource)
        XCTAssertEqual(try MediaIO.readImage(output), copy.sectorData)
        XCTAssertEqual(try MediaIO.readImage(inputImage), original)
        XCTAssertThrowsError(try HFSImport.addFiles([native], to: volume, savingTo: inputImage))
        XCTAssertThrowsError(try HFSImport.addFiles([native], to: volume, savingTo: output))
        XCTAssertEqual(try MediaIO.readImage(inputImage), original)
        XCTAssertEqual(try HFSImport.readFiles([native]).first?.resourceFork, resource)
    }

    func testNativeImportRejectsDirectoriesSymlinksAndOversizedBatchBeforeSaving() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Import-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Private import test cleanup failed: \(error)") }
        }
        let native = root.appendingPathComponent("Native")
        try MediaIO.create(Data([1, 2, 3]), at: native)
        let link = root.appendingPathComponent("Symbolic")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: native)
        XCTAssertThrowsError(try HFSImport.readFiles([link]))
        XCTAssertThrowsError(try HFSImport.readFiles([root]))
        XCTAssertThrowsError(try HFSImport.readFiles([native], maximumTotalBytes: 2))
        let output = root.appendingPathComponent("Never Created.img")
        XCTAssertThrowsError(try HFSImport.addFiles([native, link], to: HFSVolume(data: sourceImage()), savingTo: output))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
    }

    func testNativeFolderImportPreservesHierarchyForksAndFolderMetadata() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Folder-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Folder import cleanup failed: \(error)") }
        }
        let folder = root.appendingPathComponent("Folder")
        let nested = folder.appendingPathComponent("Nested")
        let empty = folder.appendingPathComponent("Empty")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: false)
        let file = nested.appendingPathComponent("Document")
        try MediaIO.create(Data("contents".utf8), at: file)
        let fork = Data("resource".utf8)
        let info = Data([0, 0, 0, 0, 0, 0, 0, 0, 0x40, 0]) + Data(repeating: 0, count: 22)
        XCTAssertEqual(fork.withUnsafeBytes { setxattr(file.path, "com.apple.ResourceFork", $0.baseAddress, fork.count, 0, XATTR_NOFOLLOW) }, 0)
        XCTAssertEqual(info.withUnsafeBytes { setxattr(folder.path, "com.apple.FinderInfo", $0.baseAddress, info.count, 0, XATTR_NOFOLLOW) }, 0)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: folder.path)
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: nested.path)
        let original = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Disk", createdAt: date))
        let destination = try HFSVolume(data: original.addingFolder(name: "Target", modifiedAt: date))
        let result = try HFSVolume(data: HFSImport.addingItems([folder], to: destination, directoryID: 16))
        let imported = try XCTUnwrap(result.entries.first { $0.name == "Folder" })
        let subfolder = try XCTUnwrap(result.entries.first { $0.name == "Nested" })
        let emptyFolder = try XCTUnwrap(result.entries.first { $0.name == "Empty" })
        let document = try XCTUnwrap(result.entries.first { $0.name == "Document" })
        XCTAssertEqual(imported.parentID, 16)
        XCTAssertEqual(subfolder.parentID, imported.id)
        XCTAssertEqual(emptyFolder.parentID, imported.id)
        XCTAssertEqual(document.parentID, subfolder.id)
        XCTAssertEqual(imported.finderInfo, info)
        XCTAssertEqual(imported.modifiedAt, date)
        XCTAssertEqual(subfolder.modifiedAt, date)
        XCTAssertEqual(try result.data(for: document), Data("contents".utf8))
        XCTAssertEqual(try result.data(for: document, fork: .resource), fork)
        try result.validateWriteAllocation()
        XCTAssertEqual(destination.entries.count, 2)
        let dc42 = try HFSVolume(data: Fixture.diskCopyImage(sectors: destination.sectorData))
        let dc42Data = try HFSImport.addingItems([folder], to: dc42, directoryID: 16)
        let dc42Result = try HFSVolume(data: dc42Data)
        XCTAssertEqual(dc42Result.imageFormat, .diskCopy42)
        let dc42File = try XCTUnwrap(dc42Result.entries.first { $0.name == "Document" })
        XCTAssertEqual(try dc42Result.data(for: dc42File, fork: .resource), fork)
        let saved = root.appendingPathComponent("Copy.image")
        try HFSImageSave.saveCopy(dc42Data, to: saved)
        XCTAssertEqual(try MediaIO.readImage(saved), dc42Data)
    }

    func testFolderImportRejectsInvalidChildrenAndCollisionsAtomically() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Folder-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: root) }
            catch { XCTFail("Folder import cleanup failed: \(error)") }
        }
        let folder = root.appendingPathComponent("Folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let file = folder.appendingPathComponent("Good")
        try MediaIO.create(Data([1]), at: file)
        let link = folder.appendingPathComponent("Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let volume = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Disk"))
        XCTAssertThrowsError(try HFSImport.addingItems([folder], to: volume))
        try FileManager.default.removeItem(at: link)
        let invalid = folder.appendingPathComponent("Name with \u{1f600}")
        try MediaIO.create(Data(), at: invalid)
        XCTAssertThrowsError(try HFSImport.addingItems([folder], to: volume))
        try FileManager.default.removeItem(at: invalid)
        let existing = try HFSVolume(data: volume.addingFolder(name: "folder"))
        XCTAssertThrowsError(try HFSImport.addingItems([folder], to: existing))
        XCTAssertThrowsError(try HFSImport.addingItems([folder, folder], to: volume))
        XCTAssertEqual(volume.entries.count, 1)
        XCTAssertEqual(existing.entries.count, 2)
    }

    func testUserProvidedImageInsertionWithoutMountingWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_INSERTION_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_INSERTION_SAMPLE for read-only source-file / in-memory insertion validation.")
        }
        let original = try Data(contentsOf: URL(fileURLWithPath: path))
        let volume = try HFSVolume(data: original)
        let file = HFSFileToImport(name: "MacFloppy Write Test", dataFork: Data("Read-only source; new image only".utf8),
                                   resourceFork: Data(repeating: 0x51, count: 512), createdAt: date, modifiedAt: date)
        let copy = try HFSVolume(data: volume.addingFiles([file], modifiedAt: date))
        let imported = try XCTUnwrap(copy.entries.first { $0.name == file.name })
        XCTAssertEqual(try copy.data(for: imported), file.dataFork)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), original)
        try HFSBTreeWriter.validate(catalog(copy), kind: .catalog)
    }

    private func sourceImage() throws -> Data {
        var source = Fixture.image()
        let volume = try HFSVolume(data: source)
        let tree = try catalog(volume)
        var rows = try BTree(data: tree).records.map(\.bytes)
        for index in rows.indices {
            let reader = Binary(bytes: rows[index])
            let body = (Int(try reader.u8(0)) + 2) & ~1
            if try reader.u8(body) == 1 {
                let id = try reader.u32(body + 6)
                rows[index].put16(id == 2 ? 2 : 1, at: body + 4)
            }
        }
        rows.append(Fixture.thread(id: 17, parent: 2, name: "Folder"))
        let rebuilt = try HFSBTreeWriter.build(rows, kind: .catalog, template: tree, blockSize: 512)
        XCTAssertEqual(rebuilt.count, 2048)
        let extents = [Extent(start: 2, count: 3), Extent(start: 10, count: 1)]
        store(rebuilt, extents: extents, into: &source)
        source.put32(UInt32(rebuilt.count), at: 1170)
        source.putExtent(start: 2, count: 3, at: 1174)
        source.putExtent(start: 10, count: 1, at: 1178)
        source[1536 + 10 / 8] |= UInt8(0x80 >> (10 % 8))
        let overflow = try HFSVolume.read(source, extents: [Extent(start: 0, count: 2)], size: 1024,
                                          blockSize: 512, allocationStart: 2048)
        let repaired = try HFSBTreeWriter.build(BTree(data: overflow).records.map(\.bytes), kind: .extents,
                                                template: overflow, blockSize: 512)
        store(repaired, extents: [Extent(start: 0, count: 2)], into: &source)
        updateCounts(&source)
        return source
    }

    private func fragmentedImage() throws -> Data {
        var source = try sourceImage()
        let original = try HFSVolume(data: source)
        let old = try HFSVolume.read(source, extents: [Extent(start: 0, count: 2)], size: 1024,
                                     blockSize: 512, allocationStart: 2048)
        let originalRows = try BTree(data: old).records.map(\.bytes)
        var blocks = 32
        var badBlocks: [Int] = []
        var tree = Data()
        for _ in 0..<8 {
            badBlocks = Array(stride(from: 12 + blocks, to: original.totalAllocationBlocks, by: 2))
            var rows = originalRows
            for index in stride(from: 0, to: badBlocks.count, by: 3) {
                var row = Data(repeating: 0, count: 20)
                row[0] = 7
                row.put32(5, at: 2)
                row.put16(UInt16(index), at: 6)
                for offset in 0..<min(3, badBlocks.count - index) {
                    row.putExtent(start: badBlocks[index + offset], count: 1, at: 8 + offset * 4)
                }
                rows.append(row)
            }
            tree = try HFSBTreeWriter.build(rows, kind: .extents, template: old, blockSize: 512)
            if blocks == tree.count / 512 { break }
            blocks = tree.count / 512
        }
        XCTAssertEqual(tree.count, blocks * 512)
        store(tree, extents: [Extent(start: 12, count: blocks)], into: &source)
        source.put32(UInt32(tree.count), at: 1154)
        source.putExtent(start: 12, count: blocks, at: 1158)
        source.putExtent(start: 0, count: 0, at: 1162)
        source[1536] &= 0x3f
        for block in Array(12..<(12 + blocks)) + badBlocks {
            source[1536 + block / 8] |= UInt8(0x80 >> (block % 8))
        }
        updateCounts(&source)
        try HFSVolume(data: source).validateWriteAllocation()
        return source
    }

    private func catalog(_ volume: HFSVolume) throws -> Data {
        try HFSVolume.read(volume.sectorData, extents: volume.catalogExtents,
                           size: Int(Binary(bytes: volume.sectorData).u32(1170)),
                           blockSize: volume.allocationBlockSize, allocationStart: volume.allocationStart)
    }

    private func store(_ bytes: Data, extents: [Extent], into source: inout Data) {
        var offset = 0
        for extent in extents {
            let count = extent.count * 512
            let start = 2048 + extent.start * 512
            source.replaceSubrange(start..<(start + count), with: bytes.subdata(in: offset..<(offset + count)))
            offset += count
        }
    }

    private func updateCounts(_ source: inout Data) {
        let free = (0..<2874).filter { source[1536 + $0 / 8] & UInt8(0x80 >> ($0 % 8)) == 0 }.count
        source.put16(UInt16(free), at: 1058)
        source.put16(1, at: 1036)
        source.put16(1, at: 1106)
        source.put32(2, at: 1108)
        source.put32(1, at: 1112)
        source.replaceSubrange((source.count - 1024)..<(source.count - 512), with: source.subdata(in: 1024..<1536))
    }
}
