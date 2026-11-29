import XCTest
@testable import HFSCore

final class FinderDesktopTests: XCTestCase {
    func testUnchangedCompressedBundleDoesNotBlockOtherEdits() throws {
        let empty = try ClassicResourceFork.empty()
        var plainBundle = Data("OTHR".utf8) + Data(repeating: 0, count: 4)
        plainBundle.put16(0xffff, at: 6)
        let mixed = try empty.addingResource(type: 0x424e444c, id: 129, name: nil, payload: plainBundle)
        let compressed = try ClassicResourceFork(data: mixed).addingResource(
            type: 0x424e444c, id: 128, name: nil,
            payload: Data([0xa8, 0x9f, 0x65, 0x72, 0, 0, 0, 0]), attributes: 1)
        var appInfo = Data(repeating: 0, count: 32)
        appInfo.replaceSubrange(0..<8, with: Data("APPLTEST".utf8))
        appInfo.put16(0x2000, at: 8)
        var desktopInfo = Data(repeating: 0, count: 32)
        desktopInfo.replaceSubrange(0..<8, with: Data("FNDRERIK".utf8))
        desktopInfo.put16(0x4000, at: 8)
        var cachedBundle = Data("TEST".utf8) + Data(repeating: 0, count: 4)
        cachedBundle.put16(0xffff, at: 6)
        let desktop = try empty.addingResource(type: 0x424e444c, id: 200, name: nil, payload: cachedBundle)
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        let image = try blank.addingFiles([
            HFSFileToImport(name: "Application", dataFork: Data(), resourceFork: compressed, finderInfo: appInfo),
            HFSFileToImport(name: "DeskTop", dataFork: Data(), resourceFork: desktop, finderInfo: desktopInfo)
        ])
        let original = try HFSVolume(data: image)
        XCTAssertThrowsError(try original.rebuildingFinderDesktop()) { error in
            XCTAssertTrue(String(describing: error).contains("compressed Finder bundle in Application"))
        }
        let edited = try original.addingFiles([HFSFileToImport(name: "Document", dataFork: Data([1]))])
        let editedVolume = try HFSVolume(data: edited)
        XCTAssertEqual(try editedVolume.synchronizingFinderDesktop(after: original), edited)
        let oldDesktop = try XCTUnwrap(original.entries.first(where: \.isFinderDesktop))
        let editedDesktop = try XCTUnwrap(editedVolume.entries.first(where: \.isFinderDesktop))
        XCTAssertEqual(try original.data(for: oldDesktop, fork: .resource),
                       try editedVolume.data(for: editedDesktop, fork: .resource))
        let app = try XCTUnwrap(original.entries.first { $0.name == "Application" })
        let deleted = try HFSVolume(data: original.deletingItems(ids: [app.id]))
        XCTAssertThrowsError(try deleted.synchronizingFinderDesktop(after: original))
        var changed = compressed
        let range = try XCTUnwrap(changed.range(of: Data([0xa8, 0x9f, 0x65, 0x72])))
        changed[range.lowerBound + 4] = 1
        let replaced = try HFSVolume(data: original.replacingFork(id: app.id, fork: .resource, with: changed))
        XCTAssertThrowsError(try replaced.synchronizingFinderDesktop(after: original))
        let withoutApp = try HFSVolume(data: original.deletingItems(ids: [app.id]))
        XCTAssertThrowsError(try original.synchronizingFinderDesktop(after: withoutApp))
        let duplicate = try HFSVolume(data: original.addingFiles([
            HFSFileToImport(name: "Other Application", dataFork: Data(), resourceFork: compressed, finderInfo: appInfo)
        ]))
        XCTAssertThrowsError(try duplicate.synchronizingFinderDesktop(after: original))
        let uncompressed = try empty.addingResource(type: 0x424e444c, id: 128, name: nil, payload: cachedBundle)
        let mixedDuplicate = try HFSVolume(data: original.addingFiles([
            HFSFileToImport(name: "Other Application", dataFork: Data(), resourceFork: uncompressed, finderInfo: appInfo)
        ]))
        XCTAssertThrowsError(try mixedDuplicate.synchronizingFinderDesktop(after: original))
    }

    func testRemovingCompressedBuiltInBundleIsRefused() throws {
        let compressed = try ClassicResourceFork.empty().addingResource(
            type: 0x424e444c, id: 128, name: nil,
            payload: Data([0xa8, 0x9f, 0x65, 0x72, 0, 0, 0, 0]), attributes: 1)
        var info = Data(repeating: 0, count: 32)
        info.replaceSubrange(0..<8, with: Data("APPLMACS".utf8))
        info.put16(0x2000, at: 8)
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        let withDesktop = try HFSVolume(data: blank.rebuildingFinderDesktop())
        let original = try HFSVolume(data: withDesktop.addingFiles([
            HFSFileToImport(name: "Application", dataFork: Data(), resourceFork: compressed, finderInfo: info)
        ]))
        let app = try XCTUnwrap(original.entries.first { $0.name == "Application" })
        let deleted = try HFSVolume(data: original.deletingItems(ids: [app.id]))
        XCTAssertThrowsError(try deleted.synchronizingFinderDesktop(after: original))
    }

    func testRemovingResourcePreservesOtherResourcesAndAllowsReuse() throws {
        let empty = try ClassicResourceFork.empty()
        var data = try empty.addingResource(type: 0x54455354, id: 1, name: Data("first".utf8),
                                            payload: Data([1]), attributes: 0x24)
        data = try ClassicResourceFork(data: data).addingResource(
            type: 0x4f544852, id: 2, name: Data("second".utf8), payload: Data([2, 3]), attributes: 0x04)
        let removed = try ClassicResourceFork(data: data).removingResource(type: 0x54455354, id: 1)
        let fork = try ClassicResourceFork(data: removed)
        XCTAssertNil(fork.resource(type: 0x54455354, id: 1))
        XCTAssertEqual(fork.resource(type: 0x4f544852, id: 2), Data([2, 3]))
        XCTAssertEqual(fork.name(type: 0x4f544852, id: 2), Data("second".utf8))
        let restored = try fork.addingResource(type: 0x54455354, id: 1, name: nil, payload: Data([4]))
        XCTAssertEqual(try ClassicResourceFork(data: restored).resource(type: 0x54455354, id: 1), Data([4]))
    }

    func testFinderRenumberedBundleAndForeignBundleArePreserved() throws {
        let creator: UInt32 = 0x54455354
        let foreignCreator: UInt32 = 0x4f544852
        let icon = Data(repeating: 0x55, count: 256)
        func bundle(_ creator: UInt32, local: UInt16, reference: UInt16, iconID: UInt16) -> Data {
            var data = Data(repeating: 0, count: 28)
            data.put32(creator, at: 0)
            data.put16(1, at: 6)
            data.put32(0x46524546, at: 8)
            data.put16(local, at: 14)
            data.put16(reference, at: 16)
            data.put32(0x49434e23, at: 18)
            data.put16(local, at: 24)
            data.put16(iconID, at: 26)
            return data
        }
        func adding(_ data: Data, _ type: UInt32, _ id: Int16, _ payload: Data) throws -> Data {
            try ClassicResourceFork(data: data).addingResource(type: type, id: id, name: nil, payload: payload)
        }
        var sourceFork = try ClassicResourceFork.empty().addingResource(
            type: 0x424e444c, id: 128, name: nil, payload: bundle(creator, local: 0, reference: 128, iconID: 128),
            attributes: 1)
        sourceFork = try adding(sourceFork, 0x424e444c, 129, bundle(foreignCreator, local: 0, reference: 128, iconID: 128))
        sourceFork = try adding(sourceFork, 0x46524546, 128, Data("APPL".utf8) + Data([0, 0, 0]))
        sourceFork = try adding(sourceFork, 0x49434e23, 128, icon)
        var desktopFork = try ClassicResourceFork.empty().addingResource(
            type: 0x424e444c, id: 200, name: nil, payload: bundle(creator, local: 1, reference: 201, iconID: 202))
        desktopFork = try adding(desktopFork, 0x46524546, 201, Data("APPL".utf8) + Data([0, 1, 0]))
        desktopFork = try adding(desktopFork, 0x49434e23, 202, icon)
        desktopFork = try adding(desktopFork, creator, 0, Data([0x77, 0x23, 0x11, 0x99, 0, 200]))
        desktopFork = try adding(desktopFork, 0x4150504c, 0,
                                 Data("TEST".utf8) + Data(repeating: 0, count: 4) + Data([11]) + Data("Application".utf8))
        desktopFork = try adding(desktopFork, 0x46434d54, 42, Data([1, 120]))
        var appInfo = Data(repeating: 0, count: 32)
        appInfo.replaceSubrange(0..<8, with: Data("APPLTEST".utf8))
        appInfo.put16(0x2000, at: 8)
        var desktopInfo = Data(repeating: 0, count: 32)
        desktopInfo.replaceSubrange(0..<8, with: Data("FNDRERIK".utf8))
        desktopInfo.put16(0x4000, at: 8)
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        let image = try blank.addingFiles([
            HFSFileToImport(name: "Application", dataFork: Data(), resourceFork: sourceFork, finderInfo: appInfo),
            HFSFileToImport(name: "DeskTop", dataFork: Data(), resourceFork: desktopFork, finderInfo: desktopInfo)
        ])
        let volume = try HFSVolume(data: image)
        XCTAssertEqual(try volume.rebuildingFinderDesktop(), image)
        let desktop = try XCTUnwrap(volume.entries.first(where: \.isFinderDesktop))
        let application = try XCTUnwrap(volume.entries.first { $0.name == "Application" })
        let deleted = try HFSVolume(data: volume.deletingItems(ids: [application.id]))
        let synchronized = try HFSVolume(data: deleted.synchronizingFinderDesktop(after: volume))
        let remainingDesktop = try XCTUnwrap(synchronized.entries.first(where: \.isFinderDesktop))
        let remaining = try ClassicResourceFork(data: synchronized.data(for: remainingDesktop, fork: .resource))
        XCTAssertNil(remaining.resource(type: 0x424e444c, id: 200))
        XCTAssertNil(remaining.resource(type: creator, id: 0))
        XCTAssertEqual(remaining.resource(type: 0x49434e23, id: 202), icon)
        XCTAssertEqual(remaining.resource(type: 0x46434d54, id: 42), Data([1, 120]))
        XCTAssertEqual(remaining.resource(type: 0x4150504c, id: 0), Data())
        let changedIcon = Data(repeating: 0xbb, count: 256)
        let newSource = try ClassicResourceFork(data: sourceFork).replacingResource(
            type: 0x49434e23, id: 128, payload: changedIcon)
        let replaced = try HFSVolume(data: volume.replacingFork(id: application.id, fork: .resource, with: newSource))
        let synchronizedIcon = try HFSVolume(data: replaced.synchronizingFinderDesktop(after: volume))
        let iconDesktop = try XCTUnwrap(synchronizedIcon.entries.first(where: \.isFinderDesktop))
        let iconResources = try ClassicResourceFork(data: synchronizedIcon.data(for: iconDesktop, fork: .resource))
        let updatedBundle = try XCTUnwrap(iconResources.resource(type: 0x424e444c, id: 200))
        let updatedIconID = Int16(bitPattern: try Binary(bytes: updatedBundle).u16(26))
        XCTAssertEqual(iconResources.resource(type: 0x49434e23, id: updatedIconID), changedIcon)
        let altered = try ClassicResourceFork(data: desktopFork).replacingResource(
            type: 0x49434e23, id: 202, payload: Data(repeating: 0xaa, count: 256))
        let changed = try volume.replacingMFSFork(id: desktop.id, fork: .resource, with: altered,
                                                  modifiedAt: Date(), allowDesktop: true)
        let rebuilt = try HFSVolume(data: HFSVolume(data: changed).rebuildingFinderDesktop())
        XCTAssertNotEqual(rebuilt.sectorData, try HFSVolume(data: changed).sectorData)
        let rebuiltDesktop = try XCTUnwrap(rebuilt.entries.first(where: \.isFinderDesktop))
        let resources = try ClassicResourceFork(data: rebuilt.data(for: rebuiltDesktop, fork: .resource))
        let rebuiltBundle = try XCTUnwrap(resources.resource(type: 0x424e444c, id: 200))
        let newIconID = Int16(bitPattern: try Binary(bytes: rebuiltBundle).u16(26))
        XCTAssertEqual(resources.resource(type: 0x49434e23, id: newIconID), icon)
        XCTAssertEqual(try rebuilt.rebuildingFinderDesktop(), rebuilt.sectorData)
    }

    func testCreatesDesktopForEmptyImagesAndIsIdempotent() throws {
        let images = [
            try HFSVolume.blankFloppyImage(name: "Disk"),
            try HFSVolume.blankMFSImage(name: "Disk")
        ]
        for image in images {
            let volume = try HFSVolume(data: image)
            let result = try volume.rebuildingFinderDesktop()
            let rebuilt = try HFSVolume(data: result)
            let desktop = try XCTUnwrap(rebuilt.entries.first(where: \.isFinderDesktop))
            let fork = try ClassicResourceFork(data: rebuilt.data(for: desktop, fork: .resource))
            XCTAssertEqual(fork.resource(type: 0x53545220, id: 0), Data([10]) + Data("Finder 1.0".utf8))
            if volume.fileSystem == .mfs {
                let disk = try XCTUnwrap(fork.resource(type: 0x464f424a, id: 0))
                XCTAssertEqual(try Binary(bytes: disk).u16(0), 4)
                XCTAssertEqual(fork.name(type: 0x464f424a, id: 0), Data("Disk".utf8))
                XCTAssertEqual(try Binary(bytes: disk).u16(60), 0)
            }
            XCTAssertEqual(try rebuilt.rebuildingFinderDesktop(), result)
            XCTAssertEqual(volume.sectorData, image)
        }
    }

    func testRejectsFileWithOnlyForeignBundle() throws {
        var bundle = Data(repeating: 0, count: 8)
        bundle.put32(0x4f544852, at: 0)
        bundle.put16(0xffff, at: 6)
        let fork = try ClassicResourceFork.empty().addingResource(
            type: 0x424e444c, id: 128, name: nil, payload: bundle)
        var info = Data(repeating: 0, count: 32)
        info.replaceSubrange(0..<8, with: Data("APPLTEST".utf8))
        info.put16(0x2000, at: 8)
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        let image = try blank.addingFiles([
            HFSFileToImport(name: "Application", dataFork: Data(), resourceFork: fork, finderInfo: info)
        ])
        let volume = try HFSVolume(data: image)
        XCTAssertThrowsError(try volume.rebuildingFinderDesktop()) { error in
            XCTAssertTrue(String(describing: error).contains("no Finder bundle in Application matches its creator"))
        }
        XCTAssertEqual(volume.sectorData, image)
    }

    func testNewMFSDesktopCountsVisibleFiles() throws {
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        var hidden = Data(repeating: 0, count: 32)
        hidden.put16(0x4000, at: 8)
        let image = try blank.addingFiles([
            HFSFileToImport(name: "Visible", dataFork: Data([1])),
            HFSFileToImport(name: "Hidden", dataFork: Data([2]), finderInfo: hidden)
        ])
        let rebuilt = try HFSVolume(data: HFSVolume(data: image).rebuildingFinderDesktop())
        let desktop = try XCTUnwrap(rebuilt.entries.first(where: \.isFinderDesktop))
        let fork = try ClassicResourceFork(data: rebuilt.data(for: desktop, fork: .resource))
        let disk = try XCTUnwrap(fork.resource(type: 0x464f424a, id: 0))
        XCTAssertEqual(try Binary(bytes: disk).u16(60), 1)
    }

    func testRebuildsMFSApplicationLocationForLongNameInFolder() throws {
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        let withFolder = try HFSVolume(data: blank.addingFolder(name: "Folder", to: 2))
        let folder = try XCTUnwrap(withFolder.entries.first { $0.isDirectory && $0.id != 2 })
        let name = String(repeating: "A", count: 63)
        var info = Data(repeating: 0, count: 32)
        info.replaceSubrange(0..<8, with: Data("APPLTEST".utf8))
        let withApp = try HFSVolume(data: withFolder.addingFiles([
            HFSFileToImport(name: name, dataFork: Data([1]), finderInfo: info)
        ], to: folder.id))
        let result = try withApp.rebuildingFinderDesktop()
        let rebuilt = try HFSVolume(data: result)
        let desktop = try XCTUnwrap(rebuilt.entries.first(where: \.isFinderDesktop))
        let fork = try ClassicResourceFork(data: rebuilt.data(for: desktop, fork: .resource))
        let record = try XCTUnwrap(fork.resource(type: 0x4150504c, id: 0))
        XCTAssertEqual(try Binary(bytes: record).u32(0), 0x54455354)
        XCTAssertEqual(try Binary(bytes: record).u32(4), 0)
        XCTAssertEqual(record[8], 63)
        XCTAssertEqual(record.subdata(in: 9..<72), Data(name.utf8))
        XCTAssertEqual(try rebuilt.rebuildingFinderDesktop(), result)
    }

    func testSynchronizesApplicationRenameAndDeletion() throws {
        let images = [try HFSVolume.blankFloppyImage(name: "Disk"), try HFSVolume.blankMFSImage(name: "Disk")]
        for image in images {
            let blank = try HFSVolume(data: image)
            var info = Data(repeating: 0, count: 32)
            info.replaceSubrange(0..<8, with: Data("APPLTEST".utf8))
            let populated = try HFSVolume(data: blank.addingFiles([
                HFSFileToImport(name: "Original", dataFork: Data([1]), finderInfo: info)
            ]))
            let initial = try HFSVolume(data: populated.rebuildingFinderDesktop())
            let application = try XCTUnwrap(initial.entries.first { $0.name == "Original" })
            let renamed = try HFSVolume(data: initial.changingItem(id: application.id, name: "Renamed"))
            let updated = try HFSVolume(data: renamed.synchronizingFinderDesktop(after: initial))
            let desktop = try XCTUnwrap(updated.entries.first(where: \.isFinderDesktop))
            let fork = try ClassicResourceFork(data: updated.data(for: desktop, fork: .resource))
            let record = try XCTUnwrap(fork.resource(type: 0x4150504c, id: 0))
            XCTAssertEqual(record[8], 7)
            XCTAssertEqual(record.subdata(in: 9..<16), Data("Renamed".utf8))

            let renamedApp = try XCTUnwrap(updated.entries.first { $0.name == "Renamed" })
            let deleted = try HFSVolume(data: updated.deletingItems(ids: [renamedApp.id]))
            let final = try HFSVolume(data: deleted.synchronizingFinderDesktop(after: updated))
            let finalDesktop = try XCTUnwrap(final.entries.first(where: \.isFinderDesktop))
            let finalFork = try ClassicResourceFork(data: final.data(for: finalDesktop, fork: .resource))
            XCTAssertEqual(finalFork.resource(type: 0x4150504c, id: 0), Data())
        }
    }

    func testRebuildsProvidedHFSImageWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_HFS_NO_DESKTOP_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_HFS_NO_DESKTOP_SAMPLE to the HFS desktop test image.")
        }
        let source = try Data(contentsOf: URL(fileURLWithPath: path))
        let volume = try HFSVolume(data: source)
        let result = try volume.rebuildingFinderDesktop()
        let rebuilt = try HFSVolume(data: result)
        let desktop = try XCTUnwrap(rebuilt.entries.first(where: \.isFinderDesktop))
        let fork = try ClassicResourceFork(data: rebuilt.data(for: desktop, fork: .resource))
        XCTAssertEqual(fork.ids(type: 0x424e444c).count, 2)
        XCTAssertNotNil(fork.resource(type: 0x4d504e54, id: 0))
        XCTAssertNotNil(fork.resource(type: 0x4345424e, id: 0))
        XCTAssertEqual(try rebuilt.rebuildingFinderDesktop(), result)
        for item in volume.entries where !item.isDirectory {
            let copy = try rebuilt.entry(id: item.id)
            XCTAssertEqual(try rebuilt.data(for: copy), try volume.data(for: item))
            XCTAssertEqual(try rebuilt.data(for: copy, fork: .resource), try volume.data(for: item, fork: .resource))
            XCTAssertEqual(copy.finderInfo, item.finderInfo)
        }
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), source)
    }

    func testSynchronizesProvidedHFSImageWithCompressedBundleWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_HFS_COMPRESSED_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_HFS_COMPRESSED_SAMPLE to the HFS compressed bundle sample.")
        }
        let url = URL(fileURLWithPath: path)
        let source = try Data(contentsOf: url)
        let original = try HFSVolume(data: source)
        XCTAssertThrowsError(try original.rebuildingFinderDesktop()) { error in
            XCTAssertTrue(String(describing: error).contains("compressed Finder bundle in SimpleText"))
        }
        let desktop = try XCTUnwrap(original.entries.first(where: \.isFinderDesktop))
        let resources = try original.data(for: desktop, fork: .resource)
        let edited = try HFSVolume(data: original.addingFiles([
            HFSFileToImport(name: "Desktop Sync Test", dataFork: Data([1]))
        ]))
        let synchronized = try HFSVolume(data: edited.synchronizingFinderDesktop(after: original))
        let newDesktop = try XCTUnwrap(synchronized.entries.first(where: \.isFinderDesktop))
        XCTAssertEqual(try synchronized.data(for: newDesktop, fork: .resource), resources)
        let application = try XCTUnwrap(original.entries.first { $0.name == "SimpleText" })
        let renamed = try HFSVolume(data: original.changingItem(id: application.id, name: "SimpleText Copy"))
        let renamedResult = try HFSVolume(data: renamed.synchronizingFinderDesktop(after: original))
        let renamedDesktop = try XCTUnwrap(renamedResult.entries.first(where: \.isFinderDesktop))
        let before = try ClassicResourceFork(data: resources)
        let after = try ClassicResourceFork(data: renamedResult.data(for: renamedDesktop, fork: .resource))
        for id in before.ids(type: 0x424e444c) {
            XCTAssertEqual(after.resource(type: 0x424e444c, id: id), before.resource(type: 0x424e444c, id: id))
        }
        let locations = try XCTUnwrap(after.resource(type: 0x4150504c, id: 0))
        XCTAssertNotNil(locations.range(of: Data("SimpleText Copy".utf8)))
        XCTAssertNotNil(renamedResult.entries.first { $0.name == "SimpleText Copy" })
        XCTAssertEqual(try Data(contentsOf: url), source)
    }

    func testPreservesProvidedMFSFoldersAndCommentsWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_MFS_COMMENT_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_MFS_COMMENT_SAMPLE to an MFS comment test image.")
        }
        let source = try Data(contentsOf: URL(fileURLWithPath: path))
        let original = try HFSVolume(data: source)
        XCTAssertThrowsError(try original.rebuildingFinderDesktop()) { error in
            XCTAssertTrue(String(describing: error).contains("not enough free MFS allocation blocks"))
        }
        let readme = try XCTUnwrap(original.entries.first { $0.name == "Lido README NOW" })
        let renamed = try HFSVolume(data: original.changingItem(id: readme.id, name: "Lido README AGAIN"))
        let synchronized = try HFSVolume(data: renamed.synchronizingFinderDesktop(after: original))
        XCTAssertNotNil(synchronized.entries.first { $0.name == "Lido README AGAIN" })
        let expendable = try XCTUnwrap(original.entries.first { $0.name == "PMount" })
        let volume = try HFSVolume(data: original.deletingItems(ids: [expendable.id]))
        let desktop = try XCTUnwrap(volume.entries.first(where: \.isFinderDesktop))
        let before = try ClassicResourceFork(data: volume.data(for: desktop, fork: .resource))
        let result = try volume.rebuildingFinderDesktop()
        let rebuilt = try HFSVolume(data: result)
        let newDesktop = try XCTUnwrap(rebuilt.entries.first(where: \.isFinderDesktop))
        let after = try ClassicResourceFork(data: rebuilt.data(for: newDesktop, fork: .resource))
        XCTAssertNotNil(after.resource(type: 0x4c49444f, id: 0))
        for type: UInt32 in [0x464f424a, 0x46434d54] {
            XCTAssertEqual(after.ids(type: type), before.ids(type: type))
            for id in before.ids(type: type) {
                XCTAssertEqual(after.resource(type: type, id: id), before.resource(type: type, id: id))
                XCTAssertEqual(after.name(type: type, id: id), before.name(type: type, id: id))
            }
        }
        let item = try XCTUnwrap(rebuilt.entries.first { $0.name == "Lido README NOW" })
        XCTAssertEqual(try rebuilt.entry(id: item.parentID).name, "Lido")
        XCTAssertEqual(try rebuilt.rebuildingFinderDesktop(), result)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: path)), source)
    }
}
