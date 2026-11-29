import XCTest
import Darwin
@testable import HFSCore
import FloppyIO

final class MFSReadingTests: XCTestCase {
    func testRenamingMFSItemsPreservesFinderComments() throws {
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        var volume = try HFSVolume(data: blank.addingFolder(name: "Folder"))
        let folder = try XCTUnwrap(volume.entries.first { $0.name == "Folder" })
        volume = try HFSVolume(data: volume.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1]))
        ], to: folder.id))
        let desktop = try XCTUnwrap(volume.entries.first(where: \.isMFSFinderDesktop))
        var fork = try ClassicResourceFork(data: volume.data(for: desktop, fork: .resource))
        let commentType: UInt32 = 0x46434d54
        let fileComment = Data([4, 116, 101, 115, 116])
        var resource = try fork.addingResource(type: commentType, id: -18391,
                                               name: Data("file".utf8), payload: fileComment)
        fork = try ClassicResourceFork(data: resource)
        resource = try fork.addingResource(type: commentType, id: -30760,
                                           name: Data("folder".utf8), payload: Data([1, 120]))
        volume = try HFSVolume(data: volume.replacingMFSFork(id: desktop.id, fork: .resource, with: resource,
                                                             modifiedAt: Date(), allowDesktop: true))
        let file = try XCTUnwrap(volume.entries.first { $0.name == "Document" })
        volume = try HFSVolume(data: volume.changingItem(id: file.id, name: "Renamed"))
        volume = try HFSVolume(data: volume.changingItem(id: folder.id, name: "Changed"))
        let resultDesktop = try XCTUnwrap(volume.entries.first(where: \.isMFSFinderDesktop))
        let result = try ClassicResourceFork(data: volume.data(for: resultDesktop, fork: .resource))
        XCTAssertNil(result.resource(type: commentType, id: -18391))
        XCTAssertNil(result.resource(type: commentType, id: -30760))
        XCTAssertEqual(result.resource(type: commentType, id: -15395), fileComment)
        XCTAssertEqual(result.name(type: commentType, id: -15395), Data("file".utf8))
        XCTAssertEqual(result.resource(type: commentType, id: -3620), Data([1, 120]))
        XCTAssertEqual(try XCTUnwrap(volume.entries.first { $0.name == "Renamed" }).parentID, folder.id)
    }

    func testRenamingMFSItemRejectsAmbiguousFinderComments() throws {
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        var volume = try HFSVolume(data: blank.addingFolder(name: "Folder"))
        volume = try HFSVolume(data: volume.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1])),
            HFSFileToImport(name: "Other", dataFork: Data([2]))
        ]))
        let desktop = try XCTUnwrap(volume.entries.first(where: \.isMFSFinderDesktop))
        var fork = try ClassicResourceFork(data: volume.data(for: desktop, fork: .resource))
        var resource = try fork.addingResource(type: 0x46434d54, id: -30760, name: nil, payload: Data([1, 120]))
        fork = try ClassicResourceFork(data: resource)
        resource = try fork.addingResource(type: 0x46434d54, id: -15395, name: nil, payload: Data([1, 121]))
        volume = try HFSVolume(data: volume.replacingMFSFork(id: desktop.id, fork: .resource, with: resource,
                                                             modifiedAt: Date(), allowDesktop: true))
        let folder = try XCTUnwrap(volume.entries.first { $0.name == "Folder" })
        let document = try XCTUnwrap(volume.entries.first { $0.name == "Document" })
        XCTAssertThrowsError(try volume.changingItem(id: folder.id, name: "Changed"))
        XCTAssertThrowsError(try volume.changingItem(id: document.id, name: "Renamed"))
    }

    func testRenamingMFSItemPreservesOtherFinderComments() throws {
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        var volume = try HFSVolume(data: blank.addingFolder(name: "Folder"))
        volume = try HFSVolume(data: volume.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1]))
        ]))
        let desktop = try XCTUnwrap(volume.entries.first(where: \.isMFSFinderDesktop))
        let fork = try ClassicResourceFork(data: volume.data(for: desktop, fork: .resource))
        var resource = try fork.addingResource(type: 0x46434d54, id: 21098, name: nil, payload: Data([1, 120]))
        let updatedFork = try ClassicResourceFork(data: resource)
        resource = try updatedFork.addingResource(type: 0x46434d54, id: -18391, name: nil, payload: Data([1, 121]))
        volume = try HFSVolume(data: volume.replacingMFSFork(id: desktop.id, fork: .resource, with: resource,
                                                             modifiedAt: Date(), allowDesktop: true))
        let document = try XCTUnwrap(volume.entries.first { $0.name == "Document" })
        volume = try HFSVolume(data: volume.changingItem(id: document.id, name: "Renamed"))
        let resultDesktop = try XCTUnwrap(volume.entries.first(where: \.isMFSFinderDesktop))
        let result = try ClassicResourceFork(data: volume.data(for: resultDesktop, fork: .resource))
        XCTAssertEqual(result.resource(type: 0x46434d54, id: 21098), Data([1, 120]))
        XCTAssertEqual(result.resource(type: 0x46434d54, id: -15395), Data([1, 121]))
    }

    func testRenamingFinderCommentOnProvidedMFSImageWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_MFS_COMMENT_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_MFS_COMMENT_SAMPLE to the MFS comment test image.")
        }
        let volume = try HFSVolume(data: Data(contentsOf: URL(fileURLWithPath: path)))
        let document = try XCTUnwrap(volume.entries.first { $0.name == "Lido README NOW" })
        let desktop = try XCTUnwrap(volume.entries.first(where: \.isMFSFinderDesktop))
        let before = try ClassicResourceFork(data: volume.data(for: desktop, fork: .resource))
        let comment = try XCTUnwrap(before.resource(type: 0x46434d54, id: -20883))
        let otherComment = try XCTUnwrap(before.resource(type: 0x46434d54, id: 9062))
        let renamed = try HFSVolume(data: volume.changingItem(id: document.id, name: "Read Me Right NOW"))
        let renamedDesktop = try XCTUnwrap(renamed.entries.first(where: \.isMFSFinderDesktop))
        let after = try ClassicResourceFork(data: renamed.data(for: renamedDesktop, fork: .resource))
        XCTAssertEqual(after.resource(type: 0x46434d54, id: -9681), comment)
        XCTAssertEqual(after.resource(type: 0x46434d54, id: 9062), otherComment)
        XCTAssertNil(after.resource(type: 0x46434d54, id: -20883))
        XCTAssertEqual(try XCTUnwrap(renamed.entries.first { $0.name == "Read Me Right NOW" }).parentID,
                       document.parentID)
    }

    func testFinderDesktopNameIsCaseInsensitiveForFoldersAndProtection() throws {
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        let first = try HFSVolume(data: blank.addingFolder(name: "Folder"))
        let folder = try XCTUnwrap(first.entries.first { $0.name == "Folder" })
        let withFile = try HFSVolume(data: first.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1]))
        ], to: folder.id))
        let desktop = try XCTUnwrap(withFile.entries.first(where: \.isMFSFinderDesktop))
        var image = withFile.sectorData
        image.replaceSubrange((desktop.catalogOffset + 51)..<(desktop.catalogOffset + 58),
                              with: Data("Desktop".utf8))
        let volume = try HFSVolume(data: image)
        let renamedDesktop = try XCTUnwrap(volume.entries.first(where: \.isMFSFinderDesktop))
        XCTAssertEqual(renamedDesktop.name, "Desktop")
        XCTAssertEqual(try XCTUnwrap(volume.entries.first { $0.name == "Document" }).parentID, folder.id)
        XCTAssertThrowsError(try volume.deletingItems(ids: [renamedDesktop.id]))
        XCTAssertThrowsError(try volume.changingItem(id: renamedDesktop.id, name: "Other"))
        XCTAssertThrowsError(try volume.replacingFork(id: renamedDesktop.id, fork: .resource, with: Data()))
        let added = try HFSVolume(data: volume.addingFolder(name: "Another"))
        XCTAssertNotNil(added.entries.first { $0.name == "Another" })
        XCTAssertEqual(added.entries.filter(\.isMFSFinderDesktop).count, 1)
    }

    func testRenameMFSVolumeUpdatesFinderDiskRecordAndPreservesFiles() throws {
        for capacity in [MFSFloppyCapacity.singleSided400K, .doubleSided800K] {
            let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Untitled", capacity: capacity))
            let withFolder = try HFSVolume(data: blank.addingFolder(name: "Folder"))
            let folder = try XCTUnwrap(withFolder.entries.first { $0.name == "Folder" })
            let volume = try HFSVolume(data: withFolder.addingFiles([
                HFSFileToImport(name: "Document", dataFork: Data([1]), resourceFork: Data([2]))
            ], to: folder.id))
            let output = try volume.renamingVolume("Renamed")
            let result = try HFSVolume(data: output)
            XCTAssertEqual(result.volumeName, "Renamed")
            XCTAssertEqual(result.sectorData.prefix(1024), volume.sectorData.prefix(1024))
            let file = try XCTUnwrap(result.entries.first { $0.name == "Document" })
            XCTAssertEqual(file.parentID, folder.id)
            XCTAssertEqual(try result.data(for: file), Data([1]))
            XCTAssertEqual(try result.data(for: file, fork: .resource), Data([2]))
            let desktop = try XCTUnwrap(result.entries.first { $0.name == "DeskTop" })
            let fork = try ClassicResourceFork(data: result.data(for: desktop, fork: .resource))
            let disk = try XCTUnwrap(fork.resource(type: 0x464f424a, id: 0))
            XCTAssertEqual(try Binary(bytes: disk).name(94, maximum: 27), "Renamed")
            XCTAssertEqual(fork.name(type: 0x464f424a, id: 0), Data("Renamed".utf8))
            XCTAssertThrowsError(try volume.renamingVolume("bad:name"))
            XCTAssertThrowsError(try volume.renamingVolume(String(repeating: "x", count: 28)))
            XCTAssertThrowsError(try HFSVolume(data: Fixture.diskCopyImage(sectors: volume.sectorData, withTags: true)).renamingVolume("New"))
            var locked = volume.sectorData
            locked.put16(0x0080, at: 1034)
            XCTAssertThrowsError(try HFSVolume(data: locked).renamingVolume("New"))
            let diskCopy = try HFSVolume(data: Fixture.diskCopyImage(sectors: volume.sectorData))
            let renamedCopy = try HFSVolume(data: diskCopy.renamingVolume("New"))
            XCTAssertEqual(renamedCopy.imageFormat, .diskCopy42)
            XCTAssertEqual(renamedCopy.volumeName, "New")
        }
    }

    func testRecoveryHidesDamagedMFSFileAndDisablesWrites() throws {
        let empty = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        var image = try empty.addingFiles([
            HFSFileToImport(name: "Bad", dataFork: Data([1])),
            HFSFileToImport(name: "Good", dataFork: Data([2]))
        ])
        let complete = try HFSVolume(data: image)
        let bad = try XCTUnwrap(complete.entries.first { $0.name == "Bad" })
        image.put32(2, at: bad.catalogOffset + 28)
        XCTAssertThrowsError(try HFSVolume(data: image))
        let recovered = try HFSVolume(data: image, recovering: true)
        XCTAssertNil(recovered.entries.first { $0.name == "Bad" })
        XCTAssertTrue(recovered.recoveryWarnings.contains { $0.contains("Bad") })
        let good = try XCTUnwrap(recovered.entries.first { $0.name == "Good" })
        XCTAssertEqual(try recovered.data(for: good), Data([2]))
        XCTAssertFalse(recovered.supportsMFSForkReplacement)
        XCTAssertThrowsError(try recovered.addingFolder(name: "New"))
        var cyclic = try empty.addingFiles([
            HFSFileToImport(name: "Loop", dataFork: Data(repeating: 1, count: 2048)),
            HFSFileToImport(name: "Good", dataFork: Data([2]))
        ])
        cyclic[1088] = 0
        cyclic[1089] = (cyclic[1089] & 0x0f) | 0x20
        let cycleRecovery = try HFSVolume(data: cyclic, recovering: true)
        XCTAssertNil(cycleRecovery.entries.first { $0.name == "Loop" })
        XCTAssertNotNil(cycleRecovery.entries.first { $0.name == "Good" })
    }

    func testRecoveryFromDamagedDesktopPlacesDependentFilesAtRoot() throws {
        var image = Fixture.mfsImage()
        image[2048] = 0x80
        image.put16(2, at: 1036)
        image.put16(387, at: 1058)
        image[1093] = 0x01
        image.put16(11, at: 2048 + 16)
        let desktop = 2108
        image[desktop] = 0x80
        image.replaceSubrange((desktop + 2)..<(desktop + 10), with: Data("FNDRERIK".utf8))
        image.put32(3, at: desktop + 18)
        image.put16(5, at: desktop + 32)
        image.put32(32, at: desktop + 34)
        image.put32(1024, at: desktop + 38)
        image.putName("DeskTop", at: desktop + 50)
        XCTAssertThrowsError(try HFSVolume(data: image))
        let recovered = try HFSVolume(data: image, recovering: true)
        let file = try XCTUnwrap(recovered.entries.first { $0.name == "MFS/File" })
        XCTAssertEqual(file.parentID, 2)
        XCTAssertEqual(try recovered.data(for: file), Fixture.dataFork)
        XCTAssertTrue(recovered.recoveryWarnings.contains { $0.contains("DeskTop") })
        XCTAssertFalse(recovered.recoveryWarnings.contains { $0.contains("MFS/File") })
        XCTAssertFalse(recovered.supportsMFSForkReplacement)
    }

    func testRenameMoveAndCopyMFSFolders() throws {
        let blank = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk"))
        var volume = try HFSVolume(data: blank.addingFolder(name: "Outer"))
        let outer = try XCTUnwrap(volume.entries.first { $0.name == "Outer" })
        volume = try HFSVolume(data: volume.addingFolder(name: "Inner", to: outer.id))
        let inner = try XCTUnwrap(volume.entries.first { $0.name == "Inner" })
        volume = try HFSVolume(data: volume.addingFiles([
            HFSFileToImport(name: "Document", dataFork: Data([1, 2]), resourceFork: Data([3]))
        ], to: inner.id))
        let file = try XCTUnwrap(volume.entries.first { $0.name == "Document" })
        volume = try HFSVolume(data: volume.changingItem(id: file.id, name: "Renamed"))
        let renamed = try XCTUnwrap(volume.entries.first { $0.name == "Renamed" })
        XCTAssertEqual(renamed.parentID, inner.id)
        XCTAssertEqual(try volume.data(for: renamed, fork: .resource), Data([3]))
        volume = try HFSVolume(data: volume.changingItem(id: inner.id, name: "Changed", parentID: 2))
        let changed = try volume.entry(id: inner.id)
        XCTAssertEqual(changed.name, "Changed")
        XCTAssertEqual(changed.parentID, 2)
        XCTAssertEqual(try volume.entry(id: renamed.id).parentID, inner.id)
        XCTAssertThrowsError(try volume.changingItem(id: inner.id, parentID: inner.id))
        volume = try HFSVolume(data: volume.changingItem(id: renamed.id, parentID: outer.id))
        XCTAssertEqual(try volume.entry(id: renamed.id).parentID, outer.id)
        let snapshot = try volume.copiedItems(ids: [outer.id])
        let copied = try HFSVolume(data: volume.addingCopiedItems(snapshot, to: inner.id))
        let folderCopy = try XCTUnwrap(copied.entries.first { $0.name == "Outer" && $0.parentID == inner.id })
        let fileCopy = try XCTUnwrap(copied.entries.first { $0.name == "Renamed copy" && $0.parentID == folderCopy.id })
        XCTAssertEqual(try copied.data(for: fileCopy), Data([1, 2]))
        XCTAssertEqual(try copied.data(for: fileCopy, fork: .resource), Data([3]))
        XCTAssertThrowsError(try copied.changingItem(id: fileCopy.id, name: "renamed"))
        XCTAssertEqual(blank.entries.count, 1)
    }

    func testCreateMFSFoldersAndImportFiles() throws {
        for capacity in [MFSFloppyCapacity.singleSided400K, .doubleSided800K] {
            let original = try HFSVolume(data: HFSVolume.blankMFSImage(name: "Disk", capacity: capacity))
            let first = try HFSVolume(data: original.addingFolder(name: "Outer"))
            let outer = try XCTUnwrap(first.entries.first { $0.name == "Outer" })
            let second = try HFSVolume(data: first.addingFolder(name: "Inner", to: outer.id))
            let inner = try XCTUnwrap(second.entries.first { $0.name == "Inner" })
            XCTAssertEqual(inner.parentID, outer.id)
            let added = try HFSVolume(data: second.addingFiles([
                HFSFileToImport(name: "Document", dataFork: Data([1, 2, 3]))
            ], to: inner.id))
            let document = try XCTUnwrap(added.entries.first { $0.name == "Document" })
            XCTAssertEqual(document.parentID, inner.id)
            XCTAssertEqual(try added.data(for: document), Data([1, 2, 3]))
            let desktop = try XCTUnwrap(added.entries.first { $0.name == "DeskTop" })
            let fork = try ClassicResourceFork(data: added.data(for: desktop, fork: .resource))
            let innerRecord = try XCTUnwrap(fork.resource(type: 0x464f424a, id: Int16(inner.id - MFSFinderFolders.folderBase)))
            XCTAssertEqual(try Binary(bytes: innerRecord).u16(60), 1)
            let deleted = try HFSVolume(data: added.deletingItems(ids: [document.id]))
            let updatedDesk = try XCTUnwrap(deleted.entries.first { $0.name == "DeskTop" })
            let updatedFork = try ClassicResourceFork(data: deleted.data(for: updatedDesk, fork: .resource))
            let updatedRecord = try XCTUnwrap(updatedFork.resource(type: 0x464f424a, id: Int16(inner.id - MFSFinderFolders.folderBase)))
            XCTAssertEqual(try Binary(bytes: updatedRecord).u16(60), 0)
            XCTAssertThrowsError(try added.addingFolder(name: "inner", to: outer.id))
            let tagged = try HFSVolume(data: Fixture.diskCopyImage(sectors: original.sectorData, withTags: true))
            XCTAssertThrowsError(try tagged.addingFolder(name: "New"))
            var locked = original.sectorData
            locked.put16(0x8000, at: 1034)
            XCTAssertThrowsError(try HFSVolume(data: locked).addingFolder(name: "New"))
        }
    }

    func testCreateFoldersOnProvidedImagesWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_FOLDER_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_FOLDER_SAMPLES to the folder sample directory.")
        }
        for name in ["Pinball Construction Set.img", "Mac Art Library Kitchen 6.img"] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent(name)
            let bytes = try Data(contentsOf: url)
            let volume = try HFSVolume(data: bytes)
            let desk = try XCTUnwrap(volume.entries.first { $0.name == "DeskTop" })
            let before = try ClassicResourceFork(data: volume.data(for: desk, fork: .resource))
            let image = try volume.addingFolder(name: "MacFloppy Test")
            let edited = try HFSVolume(data: image)
            let folder = try XCTUnwrap(edited.entries.first { $0.name == "MacFloppy Test" })
            XCTAssertEqual(folder.parentID, 2)
            let newDesk = try XCTUnwrap(edited.entries.first { $0.name == "DeskTop" })
            let after = try ClassicResourceFork(data: edited.data(for: newDesk, fork: .resource))
            for type: UInt32 in [0x464f424a, 0x53545220, 0x424e444c, 0x49434e23, 0x46524546] {
                for id in before.ids(type: type) {
                    var old = before.resource(type: type, id: id)
                    if type == 0x464f424a, id == 0, var root = old,
                       [94, 98].contains(where: { $0 < root.count && $0 + 1 + Int(root[$0]) == root.count }) {
                        let updated = try XCTUnwrap(after.resource(type: type, id: id))
                        root.replaceSubrange(60..<62, with: updated[60..<62])
                        old = root
                    }
                    XCTAssertEqual(old, after.resource(type: type, id: id))
                    XCTAssertEqual(before.name(type: type, id: id), after.name(type: type, id: id))
                }
            }
            for file in volume.entries where !file.isDirectory && file.name != "DeskTop" {
                let copy = try XCTUnwrap(edited.entries.first { !$0.isDirectory && $0.name == file.name })
                XCTAssertEqual(copy.parentID, file.parentID)
                XCTAssertEqual(copy.finderInfo, file.finderInfo)
                XCTAssertEqual(try edited.data(for: copy), try volume.data(for: file))
                XCTAssertEqual(try edited.data(for: copy, fork: .resource), try volume.data(for: file, fork: .resource))
            }
            XCTAssertEqual(try Data(contentsOf: url), bytes)
            let existingFolder = try XCTUnwrap(volume.entries.first { $0.isDirectory && $0.id != 2 })
            let renamed = try HFSVolume(data: volume.changingItem(id: existingFolder.id, name: "Renamed Folder"))
            XCTAssertEqual(try renamed.entry(id: existingFolder.id).name, "Renamed Folder")
            XCTAssertEqual(try renamed.entry(id: existingFolder.id).parentID, existingFolder.parentID)
        }
    }

    func testBlankMFSImagesCanBeEditedAndReopened() throws {
        for capacity in [MFSFloppyCapacity.singleSided400K, .doubleSided800K] {
            let image = try HFSVolume.blankMFSImage(name: "Test Disk", capacity: capacity)
            XCTAssertEqual(image.count, capacity.rawValue)
            let volume = try HFSVolume(data: image)
            XCTAssertEqual(volume.fileSystem, .mfs)
            XCTAssertEqual(volume.volumeName, "Test Disk")
            XCTAssertEqual(volume.freeAllocationBlocks, volume.totalAllocationBlocks)
            let updated = try HFSVolume(data: volume.addingFiles([
                HFSFileToImport(name: "Example", dataFork: Data(repeating: 1, count: 1500),
                                resourceFork: Data([2, 3]))
            ]))
            let file = try XCTUnwrap(updated.entries.first { $0.name == "Example" })
            XCTAssertEqual(try updated.data(for: file), Data(repeating: 1, count: 1500))
            XCTAssertEqual(try updated.data(for: file, fork: .resource), Data([2, 3]))
            let emptied = try HFSVolume(data: updated.deletingItems(ids: [file.id]))
            XCTAssertEqual(emptied.freeAllocationBlocks, volume.freeAllocationBlocks)
            XCTAssertEqual(emptied.entries.count, 1)
            let wrapped = try HFSVolume(data: Fixture.diskCopyImage(sectors: image))
            XCTAssertEqual(wrapped.fileSystem, .mfs)
            XCTAssertEqual(wrapped.freeAllocationBlocks, volume.freeAllocationBlocks)
            let bytes = Data(repeating: 0x5a, count: volume.freeAllocationBlocks * volume.allocationBlockSize)
            let full = try HFSVolume(data: volume.addingFiles([HFSFileToImport(name: "Full", dataFork: bytes)]))
            XCTAssertEqual(full.freeAllocationBlocks, 0)
            let fullFile = try XCTUnwrap(full.entries.first { $0.name == "Full" })
            XCTAssertEqual(try full.data(for: fullFile), bytes)
            XCTAssertEqual(try HFSVolume(data: full.deletingItems(ids: [fullFile.id])).freeAllocationBlocks,
                           volume.freeAllocationBlocks)
        }
        XCTAssertThrowsError(try HFSVolume.blankMFSImage(name: String(repeating: "A", count: 28)))
    }

    func testFinderFoldersAreReadFromDesktopResources() throws {
        var image = Fixture.mfsImage()
        image.put16(2, at: 1036)
        image.put32(4, at: 1054)
        image.put16(387, at: 1058)
        image[1093] = 0x01
        image.put16(11, at: 2048 + 16)
        let desktop = 2108
        image[desktop] = 0x80
        image.replaceSubrange((desktop + 2)..<(desktop + 10), with: Data("FNDRERIK".utf8))
        image.put32(3, at: desktop + 18)
        image.put16(5, at: desktop + 32)
        let resources = folderResources()
        image.put32(UInt32(resources.count), at: desktop + 34)
        image.put32(1024, at: desktop + 38)
        image.putName("DeskTop", at: desktop + 50)
        image.replaceSubrange(11264..<(11264 + resources.count), with: resources)
        let volume = try HFSVolume(data: image)
        let file = try volume.entry(id: 16)
        let parent = try volume.entry(id: file.parentID)
        let top = try volume.entry(id: parent.parentID)
        XCTAssertEqual(parent.name, "Inner")
        XCTAssertEqual(top.name, "Outer")
        XCTAssertEqual(top.parentID, 2)
        XCTAssertEqual(try volume.data(for: file), Fixture.dataFork)
        let added = try HFSVolume(data: volume.addingFiles([HFSFileToImport(name: "New", dataFork: Data([1]))]))
        let preserved = try XCTUnwrap(added.entries.first { $0.name == "MFS/File" })
        let oldDesktop = try XCTUnwrap(volume.entries.first { $0.name == "DeskTop" })
        let newDesktop = try XCTUnwrap(added.entries.first { $0.name == "DeskTop" })
        XCTAssertEqual(preserved.finderInfo, file.finderInfo)
        XCTAssertEqual(try added.entry(id: preserved.parentID).name, "Inner")
        XCTAssertEqual(try added.data(for: newDesktop, fork: .resource), try volume.data(for: oldDesktop, fork: .resource))
        XCTAssertThrowsError(try added.deletingItems(ids: [newDesktop.id]))
        var image800 = image
        image800.append(Data(repeating: 0, count: 409_600))
        let volume800 = try HFSVolume(data: image800)
        let file800 = try XCTUnwrap(volume800.entries.first { $0.name == "MFS/File" })
        XCTAssertEqual(try volume800.entry(id: file800.parentID).name, "Inner")

        image.put16(12, at: 2048 + 16)
        let missing = try HFSVolume(data: image)
        let rootFile = try missing.entry(id: 16)
        XCTAssertEqual(rootFile.parentID, 2)
        XCTAssertTrue(missing.recoveryWarnings.isEmpty)
        XCTAssertEqual(rootFile.finderInfo[14...15], Data([0, 12]))
        XCTAssertEqual(try missing.data(for: rootFile), Fixture.dataFork)
    }

    func testMissingDesktopFolderReferenceStaysAtRootWhenCreatingFolders() throws {
        var image = Fixture.mfsImage()
        image.put16(1, at: 2048 + 16)
        let volume = try HFSVolume(data: image)
        let file = try volume.entry(id: 16)
        XCTAssertEqual(file.parentID, 2)
        XCTAssertTrue(volume.recoveryWarnings.isEmpty)
        let added = try HFSVolume(data: volume.addingFolder(name: "New"))
        let folder = try XCTUnwrap(added.entries.first { $0.name == "New" })
        XCTAssertNotEqual(folder.id, MFSFinderFolders.folderBase + 1)
        let preserved = try XCTUnwrap(added.entries.first { $0.name == file.name })
        XCTAssertEqual(preserved.parentID, 2)
        XCTAssertEqual(preserved.finderInfo, file.finderInfo)
        XCTAssertEqual(try added.data(for: preserved), Fixture.dataFork)
    }

    func testReadsIndependentFinderFolderImageWhenEnabled() throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_MFS_FOLDER_SAMPLE"] else {
            throw XCTSkip("Set MACFLOPPY_MFS_FOLDER_SAMPLE to the independent folder test image.")
        }
        let volume = try HFSVolume(data: Data(contentsOf: URL(fileURLWithPath: path)))
        let outer = try XCTUnwrap(volume.entries.first { $0.name == "Outer" })
        let inner = try XCTUnwrap(volume.entries.first { $0.name == "Inner" })
        let file = try XCTUnwrap(volume.entries.first { $0.name == "Readme" })
        XCTAssertTrue(outer.isDirectory)
        XCTAssertTrue(inner.isDirectory)
        XCTAssertEqual(outer.parentID, 2)
        XCTAssertEqual(inner.parentID, outer.id)
        XCTAssertEqual(file.parentID, inner.id)
        XCTAssertGreaterThan(try volume.data(for: file).count, 0)
    }

    private func folderResources() -> Data {
        func folder(_ parent: UInt16, _ name: String) -> Data {
            var data = Data(repeating: 0, count: 94)
            data.put16(8, at: 0)
            data.put16(parent, at: 12)
            data.append(UInt8(name.utf8.count))
            data.append(contentsOf: name.utf8)
            return data
        }
        let rows: [(UInt16, Data)] = [(10, folder(0, "Outer")), (11, folder(10, "Inner"))]
        var payload = Data()
        var offsets: [Int] = []
        for (_, data) in rows {
            offsets.append(payload.count)
            var length = Data(repeating: 0, count: 4)
            length.put32(UInt32(data.count), at: 0)
            payload.append(length)
            payload.append(data)
        }
        var map = Data(repeating: 0, count: 62)
        map.put16(28, at: 24)
        map.put16(UInt16(map.count), at: 26)
        map.put16(0, at: 28)
        map.replaceSubrange(30..<34, with: Data("FOBJ".utf8))
        map.put16(1, at: 34)
        map.put16(10, at: 36)
        for index in rows.indices {
            let offset = 38 + 12 * index
            map.put16(rows[index].0, at: offset)
            map.put16(0xffff, at: offset + 2)
            map.put32(UInt32(offsets[index]), at: offset + 4)
        }
        var header = Data(repeating: 0, count: 256)
        header.put32(256, at: 0)
        header.put32(UInt32(256 + payload.count), at: 4)
        header.put32(UInt32(payload.count), at: 8)
        header.put32(UInt32(map.count), at: 12)
        map.replaceSubrange(0..<16, with: header.prefix(16))
        return header + payload + map
    }

    func testReplacesMFSForksWithoutChangingOtherData() throws {
        var raw = Fixture.mfsImage()
        raw[2048] = 0x80
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        for diskCopy in [false, true] {
            let input = diskCopy ? Fixture.diskCopyImage(sectors: raw) : raw
            let volume = try HFSVolume(data: input)
            for fork in [HFSFork.data, .resource] {
                let file = try volume.entry(id: 16)
                let old = try volume.data(for: file, fork: fork)
                let replacement = Data(repeating: 0x6a, count: old.count)
                let result = try volume.replacingFork(id: 16, fork: fork, with: replacement, modifiedAt: timestamp)
                let updated = try HFSVolume(data: result)
                let updatedFile = try updated.entry(id: 16)
                XCTAssertEqual(try updated.data(for: updatedFile, fork: fork), replacement)
                XCTAssertEqual(try updated.data(for: updatedFile, fork: fork == .data ? .resource : .data),
                               try volume.data(for: file, fork: fork == .data ? .resource : .data))
                XCTAssertEqual(updatedFile.finderInfo, file.finderInfo)
                XCTAssertEqual(updatedFile.modifiedAt, timestamp)
                XCTAssertEqual(updated.imageFormat, volume.imageFormat)
                XCTAssertEqual(volume.sectorData, raw)
            }
        }
        XCTAssertThrowsError(try HFSVolume(data: Fixture.diskCopyImage(sectors: raw, withTags: true))
            .replacingFork(id: 16, fork: .data, with: Fixture.dataFork))
        var locked = raw
        locked.put16(0x8000, at: 1034)
        XCTAssertThrowsError(try HFSVolume(data: locked).replacingFork(id: 16, fork: .data, with: Fixture.dataFork))
        XCTAssertThrowsError(try HFSVolume(data: Fixture.mfsImage())
            .replacingFork(id: 16, fork: .data, with: Fixture.dataFork))
    }

    func testResizesForksAndUpdatesAllocationMapAtomically() throws {
        var image = Fixture.mfsImage()
        image[2048] = 0x80
        let original = try HFSVolume(data: image)
        let before = try original.entry(id: 16)
        for size in [0, 1, 1024, 1025, 4000] {
            for fork in [HFSFork.data, .resource] {
                let bytes = Data((0..<size).map { UInt8($0 % 251) })
                let wrapped = try original.replacingFork(id: 16, fork: fork, with: bytes)
                let edited = try HFSVolume(data: wrapped)
                let file = try edited.entry(id: 16)
                XCTAssertEqual(try edited.data(for: file, fork: fork), bytes)
                let other: HFSFork = fork == .data ? .resource : .data
                XCTAssertEqual(try edited.data(for: file, fork: other), try original.data(for: before, fork: other))
                let oldCount = (fork == .data ? before.dataAllocatedSize : before.resourceAllocatedSize) / 1024
                XCTAssertEqual(edited.freeAllocationBlocks, original.freeAllocationBlocks + oldCount - (size + 1023) / 1024)
                XCTAssertEqual(edited.sectorData.count, image.count)
            }
        }
        XCTAssertThrowsError(try original.replacingFork(id: 16, fork: .data, with: Data(repeating: 0, count: 400_000)))
        XCTAssertEqual(original.sectorData, image)
    }

    func testReadsFragmentedMFSForksAndMetadataInRawAndDiskCopyImages() throws {
        let raw = Fixture.mfsImage()
        for image in [raw, Fixture.diskCopyImage(sectors: raw), Fixture.diskCopyImage(sectors: raw, withTags: true)] {
            let volume = try HFSVolume(data: image)
            XCTAssertEqual(volume.fileSystem, .mfs)
            XCTAssertEqual(volume.volumeName, "MFS Test")
            XCTAssertFalse(volume.supportsForkReplacement)
            XCTAssertEqual(volume.entries.count, 2)
            let file = try volume.entry(id: 16)
            XCTAssertEqual(file.parentID, 2)
            XCTAssertEqual(file.name, "MFS/File")
            XCTAssertTrue(file.isLocked)
            XCTAssertEqual(file.finderInfo, Fixture.finderInfo)
            XCTAssertEqual(file.createdAt, Date(timeIntervalSince1970: 3_800_000_000 - 2_082_844_800))
            XCTAssertEqual(try volume.data(for: file), Fixture.dataFork)
            XCTAssertEqual(try volume.data(for: file, fork: .resource), Fixture.resourceFork)
            XCTAssertNil(try volume.repairingLegacyBlankImageMetadata())
            XCTAssertThrowsError(try volume.replacingFork(id: 16, fork: .data, with: Fixture.dataFork))
            if !volume.supportsMFSForkReplacement {
                XCTAssertThrowsError(try volume.addingFiles([HFSFileToImport(name: "New", dataFork: Data())]))
            }
            if !volume.supportsMFSForkReplacement {
                XCTAssertThrowsError(try volume.addingFolder(name: "New"))
            }
            XCTAssertThrowsError(try volume.changingItem(id: 16, name: "Changed"))
            XCTAssertThrowsError(try volume.deletingItems(ids: [16]))
            let copied = try volume.copiedItems(ids: [16])
            let target = try HFSVolume(data: HFSVolume.blankFloppyImage(name: "Target"))
            let copy = try HFSVolume(data: target.addingCopiedItems(copied, to: 2))
            let copiedFile = try XCTUnwrap(copy.entries.first { $0.name == "MFS/File" })
            XCTAssertEqual(try copy.data(for: copiedFile), Fixture.dataFork)
            XCTAssertEqual(try copy.data(for: copiedFile, fork: .resource), Fixture.resourceFork)
            XCTAssertEqual(copiedFile.finderInfo, file.finderInfo)
            XCTAssertEqual(volume.sectorData, raw)
        }
    }

    func testAddsAndDeletesMFSFilesAtomically() throws {
        var image = Fixture.mfsImage()
        image[2048] = 0x80
        let original = try HFSVolume(data: image)
        let added = try HFSVolume(data: original.addingFiles([
            HFSFileToImport(name: "One", dataFork: Data(repeating: 3, count: 1500), resourceFork: Data([4, 5])),
            HFSFileToImport(name: "Two", dataFork: Data([6]))
        ]))
        let one = try XCTUnwrap(added.entries.first { $0.name == "One" })
        let two = try XCTUnwrap(added.entries.first { $0.name == "Two" })
        XCTAssertEqual(try added.data(for: one), Data(repeating: 3, count: 1500))
        XCTAssertEqual(try added.data(for: one, fork: .resource), Data([4, 5]))
        XCTAssertEqual(added.freeAllocationBlocks, original.freeAllocationBlocks - 4)
        XCTAssertThrowsError(try added.addingFiles([HFSFileToImport(name: "ONE", dataFork: Data())]))
        XCTAssertThrowsError(try added.addingFiles([HFSFileToImport(name: "Huge", dataFork: Data(repeating: 1, count: 409_600))]))
        let deleted = try HFSVolume(data: added.deletingItems(ids: [one.id, two.id]))
        XCTAssertEqual(deleted.freeAllocationBlocks, original.freeAllocationBlocks)
        let kept = try XCTUnwrap(deleted.entries.first { $0.name == "MFS/File" })
        XCTAssertEqual(try deleted.data(for: kept), Fixture.dataFork)
        XCTAssertEqual(try deleted.data(for: kept, fork: .resource), Fixture.resourceFork)
        XCTAssertEqual(original.sectorData, image)
    }

    func testMFSCopyAndContainerSafety() throws {
        var image = Fixture.mfsImage()
        image[2048] = 0x80
        image[2172] = 0x80
        for input in [image, Fixture.diskCopyImage(sectors: image)] {
            let original = try HFSVolume(data: input)
            let copied = try original.copiedItems(ids: [16])
            let updated = try HFSVolume(data: original.addingCopiedItems(copied, to: 2))
            let copy = try XCTUnwrap(updated.entries.first { $0.name == "MFS/File copy" })
            XCTAssertEqual(try updated.data(for: copy), Fixture.dataFork)
            XCTAssertEqual(try updated.data(for: copy, fork: .resource), Fixture.resourceFork)
            XCTAssertEqual(updated.imageFormat, original.imageFormat)
        }
        let tagged = try HFSVolume(data: Fixture.diskCopyImage(sectors: image, withTags: true))
        XCTAssertThrowsError(try tagged.addingFiles([HFSFileToImport(name: "New", dataFork: Data())]))
        XCTAssertThrowsError(try tagged.deletingItems(ids: [16]))
        image.put16(0x8000, at: 1034)
        let locked = try HFSVolume(data: image)
        XCTAssertThrowsError(try locked.addingFiles([HFSFileToImport(name: "New", dataFork: Data())]))
        XCTAssertThrowsError(try locked.deletingItems(ids: [16]))
    }

    func testMFSDirectoryFullAndReusingEarlierSector() throws {
        var image = Fixture.mfsImage()
        image[2048] = 0x80
        let original = try HFSVolume(data: image)
        let files = (0..<47).map {
            HFSFileToImport(name: String(format: "%02d", $0) + String(repeating: "a", count: 61),
                            dataFork: Data())
        }
        let full = try HFSVolume(data: original.addingFiles(files))
        XCTAssertThrowsError(try full.addingFiles([HFSFileToImport(name: String(repeating: "z", count: 63), dataFork: Data())]))
        let first = try XCTUnwrap(full.entries.first { $0.name == files[0].name })
        let reduced = try HFSVolume(data: full.deletingItems(ids: [first.id]))
        let restored = try HFSVolume(data: reduced.addingFiles([HFSFileToImport(name: String(repeating: "z", count: 63), dataFork: Data())]))
        XCTAssertEqual(restored.entries.filter { !$0.isDirectory }.count, 48)
        XCTAssertNotNil(restored.entries.first { $0.name == files[46].name })
    }

    func testRefusesDamagedMFSAllocationAndDirectory() throws {
        let raw = Fixture.mfsImage()
        let corruptions: [(inout Data) -> Void] = [
            { $0[1089] = 0x20 }, // Block 2 points to itself.
            { $0.put16(4, at: 2048 + 32) }, // Resource fork overlaps data.
            { $0.put32(2049, at: 2048 + 24) },
            { $0.put16(1, at: 1052) },
            { $0.put16(387, at: 1058) },
            { $0.put16(2, at: 1036) },
            { $0[2048 + 50] = 64 },
            { $0[1092] = 0x11 } // Unclaimed allocated block.
        ]
        for (index, corrupt) in corruptions.enumerated() {
            var image = raw
            corrupt(&image)
            XCTAssertThrowsError(try HFSVolume(data: image), "corruption \(index)")
        }
    }

    func testExportsMFSForksAndFinderInfo() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-MFS-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: directory) }
            catch { XCTFail("MFS test cleanup failed: \(error)") }
        }
        let volume = try HFSVolume(data: Fixture.mfsImage())
        let destination = directory.appendingPathComponent("Export")
        try HFSExport.export(volume, to: destination)
        let file = destination.appendingPathComponent("MFS:File")
        XCTAssertEqual(try Data(contentsOf: file), Fixture.dataFork)
        XCTAssertEqual(try Data(contentsOf: file.appendingPathComponent("..namedfork/rsrc")), Fixture.resourceFork)
        var finder = Data(repeating: 0, count: 32)
        let count = finder.withUnsafeMutableBytes {
            getxattr(file.path, "com.apple.FinderInfo", $0.baseAddress, 32, 0, XATTR_NOFOLLOW)
        }
        XCTAssertEqual(count, 32)
        XCTAssertEqual(finder, Fixture.finderInfo)
        XCTAssertThrowsError(try HFSExport.export(volume, to: destination))
    }

    func testUserProvidedMFSImagesWhenEnabled() throws {
        guard let directory = ProcessInfo.processInfo.environment["MACFLOPPY_MFS_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_MFS_SAMPLES to the directory containing the two Mac Gallery images.")
        }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-MFS-Samples-\(UUID())")
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer {
            do { try FileManager.default.removeItem(at: temporary) }
            catch { XCTFail("MFS sample test cleanup failed: \(error)") }
        }
        for (number, count) in [(1, 23), (2, 21)] {
            let url = URL(fileURLWithPath: directory).appendingPathComponent("Mac Gallery Disk \(number).img")
            let data = try Data(contentsOf: url)
            let volume = try HFSVolume(data: data)
            XCTAssertEqual(volume.fileSystem, .mfs)
            XCTAssertEqual(volume.volumeName, "MacGallery#\(number)")
            XCTAssertEqual(volume.entries.count - 1, count)
            let desktop = try XCTUnwrap(volume.entries.first { $0.name == "DeskTop" })
            XCTAssertThrowsError(try volume.replacingFork(id: desktop.id, fork: .resource, with: Data()))
            let output = temporary.appendingPathComponent("Disk \(number)")
            try HFSExport.export(volume, to: output)
            for entry in volume.entries where !entry.isDirectory {
                XCTAssertEqual(try volume.data(for: entry).count, entry.dataSize)
                XCTAssertEqual(try volume.data(for: entry, fork: .resource).count, entry.resourceSize)
                let file = output.appendingPathComponent(HFSExport.nativeName(for: entry))
                XCTAssertEqual(try Data(contentsOf: file), try volume.data(for: entry))
                if entry.resourceSize > 0 {
                    XCTAssertEqual(try Data(contentsOf: file.appendingPathComponent("..namedfork/rsrc")),
                                   try volume.data(for: entry, fork: .resource))
                }
            }
            XCTAssertEqual(try Data(contentsOf: url), data)
        }
    }
}
