import XCTest
import DiskArbitration
import ServiceManagement
import HFSCore
import Darwin
@testable import FloppyIO
@testable import MacFloppyApp

@MainActor
private final class FloppyPresence {
    var present = true
}

@MainActor
private final class FakeFloppyAccess: PhysicalFloppyAccess {
    let original: Data
    var saved: [Data] = []
    var captureCount = 0
    var directWrites: [Data] = []
    var failure: Error?
    var backup: URL?
    var pauseCapture: CheckedContinuation<Void, Never>?
    var shouldPauseCapture = false

    init(original: Data) { self.original = original }

    func capture(device: String) async throws -> (image: Data, token: String) {
        captureCount += 1
        if shouldPauseCapture {
            await withCheckedContinuation { pauseCapture = $0 }
        }
        return (original, "test-snapshot")
    }

    func save(token: String, image: Data) async throws {
        XCTAssertEqual(token, "test-snapshot")
        if let backup { XCTAssertEqual(try Data(contentsOf: backup), original) }
        if let failure { throw failure }
        saved.append(image)
    }

    func writeWithoutBackup(device: String, image: Data) async throws {
        if let failure { throw failure }
        directWrites.append(image)
    }
}

final class PhysicalFloppyTests: XCTestCase {
    @MainActor
    func testFloppyWriteCanStartWithEmptyConnectedDrive() {
        let delegate = ApplicationDelegate()
        delegate.physicalAccessEnabled = true
        XCTAssertFalse(delegate.beginFloppyWrite())
        delegate.updateFloppyDriveCount(1)
        XCTAssertTrue(delegate.requestedDevices.isEmpty)
        XCTAssertTrue(delegate.beginFloppyWrite())
        delegate.endFloppyWrite()
        delegate.updateFloppyDriveCount(2)
        XCTAssertFalse(delegate.beginFloppyWrite())
        delegate.updateFloppyDriveCount(0)
        XCTAssertFalse(delegate.beginFloppyWrite())
    }

    @MainActor
    func testFloppyDriveProductDetectionDoesNotTreatOtherUSBStorageAsFloppy() {
        XCTAssertTrue(FloppyDriveMonitor.isFloppyProduct("USBFDC GOLD-1.0"))
        XCTAssertTrue(FloppyDriveMonitor.isFloppyProduct("USB Floppy Drive"))
        XCTAssertFalse(FloppyDriveMonitor.isFloppyProduct("Portable SSD T5"))
        XCTAssertFalse(FloppyDriveMonitor.isFloppyProduct(""))
    }

    @MainActor
    func testXPCErrorAndReplyCallbacksCanRunOffMainThread() async throws {
        do {
            let _: Void = try await withCheckedThrowingContinuation { continuation in
                let reply = DeviceReply(continuation)
                let handler = reply.errorHandler(context: "Disk write outcome is unknown.")
                DispatchQueue.global().async {
                    handler(NSError(domain: "test.helper", code: 1))
                    reply.writeHandler()(nil)
                }
            }
            XCTFail("Expected the helper error")
        } catch {
            XCTAssertTrue(String(describing: error).contains("outcome is unknown"))
        }

        let captured: (image: Data, token: String) = try await withCheckedThrowingContinuation { continuation in
            let reply = DeviceReply(continuation)
            let handler = reply.captureHandler()
            DispatchQueue.global().async { handler(Data([1, 2]), "token", nil) }
        }
        XCTAssertEqual(captured.image, Data([1, 2]))
        XCTAssertEqual(captured.token, "token")

        let _: Void = try await withCheckedThrowingContinuation { continuation in
            let reply = DeviceReply(continuation)
            let handler = reply.writeHandler()
            DispatchQueue.global().async { handler(nil) }
        }
    }

    @MainActor
    func testWritePreparationSuppressesCaptureAndRejectsRemovedOrReinsertedMedia() throws {
        let delegate = ApplicationDelegate()
        delegate.physicalAccessEnabled = true
        delegate.updateFloppyDriveCount(1)
        var requests: [ImageWindowRequest] = []
        delegate.installOpenHandler { requests.append($0) }
        delegate.physicalDiskInserted("/dev/disk999")
        XCTAssertEqual(requests.count, 1)
        XCTAssertTrue(delegate.beginFloppyWrite())
        XCTAssertFalse(delegate.beginFloppyWrite())
        delegate.physicalDiskRemoved("/dev/disk999")
        delegate.physicalDiskInserted("/dev/disk999")
        XCTAssertEqual(requests.count, 1)
        let first = try XCTUnwrap(delegate.floppyWriteGeneration("/dev/disk999"))
        XCTAssertTrue(delegate.isFloppyWriteTarget("/dev/disk999", generation: first))
        delegate.physicalDiskRemoved("/dev/disk999")
        XCTAssertFalse(delegate.isFloppyWriteTarget("/dev/disk999", generation: first))
        delegate.physicalDiskInserted("/dev/disk999")
        XCTAssertFalse(delegate.isFloppyWriteTarget("/dev/disk999", generation: first))
        let second = try XCTUnwrap(delegate.floppyWriteGeneration("/dev/disk999"))
        XCTAssertTrue(delegate.isFloppyWriteTarget("/dev/disk999", generation: second))
        delegate.physicalDiskInserted("/dev/disk998")
        XCTAssertFalse(delegate.isFloppyWriteTarget("/dev/disk999", generation: second))
        delegate.endFloppyWrite()
        XCTAssertFalse(delegate.isFloppyWriteTarget("/dev/disk999", generation: second))
    }

    @MainActor
    func testInsertedFloppyBacksUpBeforeWritingWithoutOpeningTargetVolume() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Inserted-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = Data(repeating: 0, count: MediaIO.floppySize)
        let access = FakeFloppyAccess(original: original)
        let image = try HFSVolume.blankFloppyImage(name: "Source")
        let url = directory.appendingPathComponent("Source.img")
        try image.write(to: url)
        let source = Model()
        source.physicalAccessFactory = { access }
        source.openImage(at: url)
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        let backup = directory.appendingPathComponent("Backup.img")
        access.backup = backup
        var completed = false
        source.writeInsertedFloppy(device: "/dev/disk999", backup: backup, stillPresent: { true }, completion: { completed = true })
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(completed)
        XCTAssertNil(source.error)
        XCTAssertEqual(access.captureCount, 1)
        XCTAssertEqual(access.saved, [image])
        XCTAssertTrue(access.directWrites.isEmpty)
        XCTAssertEqual(try Data(contentsOf: backup), original)
        XCTAssertEqual(try Data(contentsOf: url), image)
    }

    @MainActor
    func testInsertedFloppySkipBackupDoesNotCaptureAndChangedDiskStopsWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-InsertedSkip-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let access = FakeFloppyAccess(original: Data(repeating: 0, count: MediaIO.floppySize))
        let image = try HFSVolume.blankFloppyImage(name: "Source")
        let url = directory.appendingPathComponent("Source.img")
        try image.write(to: url)
        let source = Model()
        source.physicalAccessFactory = { access }
        source.openImage(at: url)
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        source.writeInsertedFloppy(device: "/dev/disk999", backup: nil, stillPresent: { true }, completion: {})
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(source.error)
        XCTAssertEqual(access.captureCount, 0)
        XCTAssertTrue(access.saved.isEmpty)
        XCTAssertEqual(access.directWrites, [image])
        XCTAssertTrue(source.status.contains("No backup was created"))
        source.writeInsertedFloppy(device: "/dev/disk999", backup: nil, stillPresent: { false }, completion: {})
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(source.error)
        XCTAssertEqual(access.directWrites, [image])
    }

    @MainActor
    func testInsertedFloppyBackupFailureAndRemovalDuringCaptureNeverWrite() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-InsertedFailure-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let access = FakeFloppyAccess(original: Data(repeating: 0, count: MediaIO.floppySize))
        let image = try HFSVolume.blankFloppyImage(name: "Source")
        let url = directory.appendingPathComponent("Source.img")
        try image.write(to: url)
        let source = Model()
        source.physicalAccessFactory = { access }
        source.openImage(at: url)
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        let backup = directory.appendingPathComponent("Existing.img")
        try Data([7]).write(to: backup)
        source.writeInsertedFloppy(device: "/dev/disk999", backup: backup, stillPresent: { true }, completion: {})
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(source.error)
        XCTAssertEqual(try Data(contentsOf: backup), Data([7]))
        XCTAssertTrue(access.saved.isEmpty)
        XCTAssertTrue(access.directWrites.isEmpty)

        source.error = nil
        access.shouldPauseCapture = true
        let presence = FloppyPresence()
        let nextBackup = directory.appendingPathComponent("Backup.img")
        source.writeInsertedFloppy(device: "/dev/disk999", backup: nextBackup, stillPresent: { presence.present }, completion: {})
        while access.pauseCapture == nil { try await Task.sleep(for: .milliseconds(10)) }
        presence.present = false
        access.pauseCapture?.resume()
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(source.error)
        XCTAssertFalse(FileManager.default.fileExists(atPath: nextBackup.path))
        XCTAssertTrue(access.saved.isEmpty)
        XCTAssertTrue(access.directWrites.isEmpty)
    }

    func testDirectFloppyWriteChecksIdentityAndVerifiesBytes() throws {
        let original = Data(repeating: 0, count: MediaIO.floppySize)
        let image = try HFSVolume.blankFloppyImage(name: "Source")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Direct-\(UUID()).img")
        try original.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { return XCTFail("Cannot open temporary test image.") }
        defer { close(fd) }
        XCTAssertThrowsError(try MediaIO.writeFloppyContentsWithoutBackup(image, to: fd) { false })
        XCTAssertEqual(try Data(contentsOf: url), original)
        try MediaIO.writeFloppyContentsWithoutBackup(image, to: fd) { true }
        XCTAssertEqual(try Data(contentsOf: url), image)
    }

    @MainActor
    func testWritingUntaggedDiskCopyUsesOnlySectorsAndRejectsTaggedImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-DC42Write-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let sectors = try HFSVolume.blankFloppyImage(name: "Source")
        func diskCopy(tagged: Bool) -> Data {
            var header = Data(repeating: 0, count: 84)
            func put32(_ value: UInt32, at offset: Int) {
                for i in 0..<4 { header[offset + i] = UInt8(truncatingIfNeeded: value >> (24 - 8 * i)) }
            }
            let tags = Data(repeating: 0, count: tagged ? sectors.count / 512 * 12 : 0)
            var sum: UInt32 = 0
            for i in stride(from: 0, to: sectors.count, by: 2) {
                sum = sum &+ (UInt32(sectors[i]) << 8 | UInt32(sectors[i + 1]))
                sum = (sum >> 1) | (sum << 31)
            }
            put32(UInt32(sectors.count), at: 64)
            put32(UInt32(tags.count), at: 68)
            put32(sum, at: 72)
            header[80] = 3
            header[82] = 1
            return header + sectors + tags
        }
        let url = directory.appendingPathComponent("Source.image")
        let original = diskCopy(tagged: false)
        try original.write(to: url)
        let access = FakeFloppyAccess(original: Data(repeating: 0, count: MediaIO.floppySize))
        let source = Model()
        source.physicalAccessFactory = { access }
        source.openImage(at: url)
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(source.canWriteToFloppy)
        source.writeInsertedFloppy(device: "/dev/disk999", backup: nil, stillPresent: { true }, completion: {})
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(source.error)
        XCTAssertEqual(access.directWrites, [sectors])
        XCTAssertEqual(try Data(contentsOf: url), original)
        let taggedURL = directory.appendingPathComponent("Tagged.image")
        try diskCopy(tagged: true).write(to: taggedURL)
        source.openImage(at: taggedURL)
        while source.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(source.canWriteToFloppy)
    }

    @MainActor
    func testNewWindowHandlerDoesNotReopenPresentFloppy() async throws {
        let delegate = ApplicationDelegate()
        var requests: [ImageWindowRequest] = []
        delegate.physicalDiskInserted("/dev/disk999")
        delegate.physicalDiskInserted("/dev/disk999")
        delegate.installOpenHandler { requests.append($0) }
        XCTAssertEqual(requests.count, 1)
        let access = FakeFloppyAccess(original: try HFSVolume.blankFloppyImage(name: "Physical"))
        let model = Model()
        model.physicalAccessFactory = { access }
        delegate.register(model)
        model.openPhysicalDisk("/dev/disk999")
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        delegate.installOpenHandler { requests.append($0) }
        delegate.physicalDiskInserted("/dev/disk999")
        model.openPhysicalDisk("/dev/disk999")
        XCTAssertEqual(requests.count, 1)
        XCTAssertEqual(access.captureCount, 1)
        delegate.physicalDiskRemoved("/dev/disk999")
        delegate.physicalDiskInserted("/dev/disk999")
        XCTAssertEqual(requests.count, 2)
        XCTAssertEqual(model.physicalDisk?.present, false)
    }

    @MainActor
    func testPhysicalSaveWithoutBackupRetainsFailureAndRemovalGuards() async throws {
        let access = FakeFloppyAccess(original: try HFSVolume.blankFloppyImage(name: "Physical"))
        let model = Model()
        model.physicalAccessFactory = { access }
        model.openPhysicalDisk("/dev/disk999")
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        let image = try XCTUnwrap(model.volume).addingFiles([HFSFileToImport(name: "Added", dataFork: Data([1]))])
        let volume = try HFSVolume(data: image)
        model.applyCopiedImage(image, volume: volume, catalog: ImageIconCatalog(volume: volume), destination: 2)
        model.savePhysicalDisk(backup: nil)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertEqual(access.saved, [image])
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertTrue(model.status.contains("No backup was created"))

        model.applyCopiedImage(image, volume: volume, catalog: ImageIconCatalog(volume: volume), destination: 2)
        access.failure = MediaError.message("Read-back failed; disk may be partially written.")
        model.savePhysicalDisk(backup: nil)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.error?.contains("No backup was created") == true)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertFalse(model.canSave)
        XCTAssertEqual(model.physicalDisk?.present, false)
        XCTAssertEqual(access.saved, [image])
        XCTAssertFalse(model.busy)
    }

    @MainActor
    func testWriteButtonRejectsBusyDirtyAndWrongCapacityImages() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-WriteFormats-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let model = Model()
        XCTAssertFalse(model.canWriteToFloppy)
        let image = try HFSVolume.blankFloppyImage(name: "Source")
        let url = directory.appendingPathComponent("Source.img")
        try image.write(to: url)
        model.openImage(at: url)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.canWriteToFloppy)
        model.busy = true
        XCTAssertFalse(model.canWriteToFloppy)
        model.busy = false
        var dirty = image
        dirty[1034] &= ~UInt8(0x01)
        let dirtyVolume = try HFSVolume(data: dirty)
        model.applyCopiedImage(dirty, volume: dirtyVolume, catalog: ImageIconCatalog(volume: dirtyVolume), destination: 2)
        XCTAssertFalse(model.canWriteToFloppy)
        let small = try HFSVolume.blankFloppyImage(name: "Small", capacity: .doubleDensity800K)
        let smallVolume = try HFSVolume(data: small)
        model.applyCopiedImage(small, volume: smallVolume, catalog: ImageIconCatalog(volume: smallVolume), destination: 2)
        XCTAssertFalse(model.canWriteToFloppy)
    }

    @MainActor
    func testMissingAndUnregisteredHelpersCanBeRegistered() {
        XCTAssertTrue(ApplicationDelegate.shouldRegisterPhysicalService(.notFound))
        XCTAssertTrue(ApplicationDelegate.shouldRegisterPhysicalService(.notRegistered))
        XCTAssertFalse(ApplicationDelegate.shouldRegisterPhysicalService(.requiresApproval))
        XCTAssertFalse(ApplicationDelegate.shouldRegisterPhysicalService(.enabled))
    }

    @MainActor
    func testDetectionRejectsOtherDevicesAndCapacities() {
        let description: [String: Any] = [
            kDADiskDescriptionMediaWholeKey as String: true,
            kDADiskDescriptionMediaRemovableKey as String: true,
            kDADiskDescriptionDeviceInternalKey as String: false,
            kDADiskDescriptionDeviceProtocolKey as String: "USB",
            kDADiskDescriptionMediaSizeKey as String: NSNumber(value: 1_474_560),
            kDADiskDescriptionDeviceModelKey as String: "USB FDC"
        ]
        XCTAssertTrue(FloppyMonitor.eligible(description))
        var fdcDescription = description
        fdcDescription.removeValue(forKey: kDADiskDescriptionDeviceInternalKey as String)
        fdcDescription.removeValue(forKey: kDADiskDescriptionDeviceProtocolKey as String)
        XCTAssertTrue(FloppyMonitor.eligible(fdcDescription))
        fdcDescription[kDADiskDescriptionDeviceModelKey as String] = "USB Flash Disk"
        XCTAssertFalse(FloppyMonitor.eligible(fdcDescription))
        var inserted: [String] = []
        var removed: [String] = []
        let monitor = FloppyMonitor(inserted: { inserted.append($0) }, removed: { removed.append($0) })
        monitor.observe(device: "/dev/disk999", description: description)
        monitor.observe(device: "/dev/disk999", description: description)
        monitor.observe(device: "/dev/disk999", description: [:])
        monitor.observe(device: "/dev/disk999", description: description)
        XCTAssertEqual(inserted, ["/dev/disk999", "/dev/disk999"])
        XCTAssertEqual(removed, ["/dev/disk999"])
        for (key, value) in [
            (kDADiskDescriptionMediaWholeKey as String, false as Any),
            (kDADiskDescriptionDeviceInternalKey as String, true as Any),
            (kDADiskDescriptionMediaSizeKey as String, NSNumber(value: 2_000_000_000_000) as Any),
            (kDADiskDescriptionDeviceProtocolKey as String, "SATA" as Any),
            (kDADiskDescriptionDeviceModelKey as String, "USB Flash Disk" as Any)
        ] {
            var changed = description
            changed[key] = value
            XCTAssertFalse(FloppyMonitor.eligible(changed))
        }
    }

    @MainActor
    func testPhysicalSnapshotEditingImageCopyAndBackedUpSave() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Physical-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try HFSVolume.blankFloppyImage(name: "Physical")
        let access = FakeFloppyAccess(original: original)
        let model = Model()
        model.physicalAccessFactory = { access }
        model.openPhysicalDisk("/dev/disk999")
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertEqual(model.volume?.volumeName, "Physical")
        XCTAssertEqual(model.physicalDisk?.device, "/dev/disk999")
        let file = directory.appendingPathComponent("File")
        try Data("physical edit".utf8).write(to: file)
        XCTAssertTrue(model.insertFiles([file], directoryID: 2))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        let edited = try XCTUnwrap(model.volume?.sectorData)
        XCTAssertNotEqual(edited, original)
        let output = directory.appendingPathComponent("Copy.img")
        model.saveImage(asCopy: true, to: output)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try Data(contentsOf: output), edited)
        XCTAssertTrue(access.saved.isEmpty)
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertTrue(model.canSave)
        access.backup = directory.appendingPathComponent("Backup.img")
        model.savePhysicalDisk(backup: try XCTUnwrap(access.backup))
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.error)
        XCTAssertEqual(access.saved, [edited])
        XCTAssertFalse(model.hasUnsavedChanges)
        XCTAssertEqual(try Data(contentsOf: try XCTUnwrap(access.backup)), original)
        model.physicalDiskRemoved("/dev/disk999")
        XCTAssertFalse(model.canSave)
        XCTAssertNotNil(model.volume)
    }

    @MainActor
    func testBackupCollisionAndFailedWritePreserveEdits() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-PhysicalFail-\(UUID())")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let access = FakeFloppyAccess(original: try HFSVolume.blankFloppyImage(name: "Physical"))
        let model = Model()
        model.physicalAccessFactory = { access }
        model.openPhysicalDisk("/dev/disk999")
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        let copy = try XCTUnwrap(model.volume)
        let image = try copy.addingFiles([HFSFileToImport(name: "Added", dataFork: Data([1]))])
        let volume = try HFSVolume(data: image)
        model.applyCopiedImage(image, volume: volume, catalog: ImageIconCatalog(volume: volume), destination: 2)
        let backup = directory.appendingPathComponent("Existing.img")
        try Data([2]).write(to: backup)
        model.savePhysicalDisk(backup: backup)
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.error)
        XCTAssertTrue(access.saved.isEmpty)
        XCTAssertEqual(try Data(contentsOf: backup), Data([2]))
        XCTAssertTrue(model.hasUnsavedChanges)
        XCTAssertFalse(model.canSave)

        let failed = Model()
        failed.physicalAccessFactory = { access }
        failed.openPhysicalDisk("/dev/disk999")
        while failed.busy { try await Task.sleep(for: .milliseconds(10)) }
        failed.applyCopiedImage(image, volume: volume, catalog: ImageIconCatalog(volume: volume), destination: 2)
        access.failure = MediaError.message("Disk changed. No write performed.")
        let newBackup = directory.appendingPathComponent("Before.img")
        failed.savePhysicalDisk(backup: newBackup)
        while failed.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(failed.error)
        XCTAssertTrue(failed.hasUnsavedChanges)
        XCTAssertFalse(failed.canSave)
        XCTAssertEqual(try Data(contentsOf: newBackup), access.original)
        failed.saveImage(asCopy: true, to: directory.appendingPathComponent("Salvage.img"))
        while failed.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(try Data(contentsOf: directory.appendingPathComponent("Salvage.img")), image)
    }

    @MainActor
    func testRemovalDuringCaptureKeepsSnapshotButDisablesDiskSave() async throws {
        let access = FakeFloppyAccess(original: try HFSVolume.blankFloppyImage(name: "Physical"))
        access.shouldPauseCapture = true
        let model = Model()
        model.physicalAccessFactory = { access }
        model.openPhysicalDisk("/dev/disk999")
        while access.pauseCapture == nil { try await Task.sleep(for: .milliseconds(10)) }
        model.physicalDiskRemoved("/dev/disk999")
        access.pauseCapture?.resume()
        while model.busy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.volume)
        XCTAssertEqual(model.physicalDisk?.present, false)
        XCTAssertFalse(model.canSave)
    }

    func testPhysicalSaveRejectsWrongSizeAndDirtyImageBeforeDeviceAccess() throws {
        let original = try HFSVolume.blankFloppyImage(name: "Physical")
        XCTAssertNoThrow(try MediaIO.validateFloppySave(original, original: original))
        let small = try HFSVolume.blankFloppyImage(name: "Small", capacity: .doubleDensity800K)
        XCTAssertThrowsError(try MediaIO.saveFloppy(small, device: "/dev/disk999", original: original))
        var dirty = original
        dirty[1034] &= ~UInt8(0x01)
        XCTAssertThrowsError(try MediaIO.validateFloppySave(dirty, original: original))
    }

    func testCompareBeforeWriteRefusesChangedMediaAndVerifiesCompleteSave() throws {
        let original = try HFSVolume.blankFloppyImage(name: "Physical")
        let volume = try HFSVolume(data: original)
        let edited = try volume.addingFiles([HFSFileToImport(name: "File", dataFork: Data([1, 2]))])
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-DeviceIO-\(UUID()).img")
        try original.write(to: url, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: url) }
        let fd = open(url.path, O_RDWR | O_NOFOLLOW)
        guard fd >= 0 else { return XCTFail("Cannot open temporary test image.") }
        defer { close(fd) }
        XCTAssertThrowsError(try MediaIO.saveFloppyContents(edited, to: fd, replacing: original) { false })
        XCTAssertEqual(try Data(contentsOf: url), original)
        var changed = original
        changed[100] ^= 1
        try MediaIO.write(changed, to: fd)
        XCTAssertThrowsError(try MediaIO.saveFloppyContents(edited, to: fd, replacing: original) { true })
        XCTAssertEqual(try Data(contentsOf: url), changed)
        try MediaIO.write(original, to: fd)
        try MediaIO.saveFloppyContents(edited, to: fd, replacing: original) { true }
        XCTAssertEqual(try Data(contentsOf: url), edited)
    }
}
