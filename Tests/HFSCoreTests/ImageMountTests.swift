import Darwin
import Foundation
import XCTest
import HFSCore
@testable import FloppyIO

final class ImageMountTests: XCTestCase {
    func testReadOnlySnapshotMountAndOwnedEject() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = FakeMountSystem()
        let mounter = makeMounter(root, system)
        let original = Fixture.diskCopyImage()
        let mounted = try mounter.mount(HFSVolume(data: original))
        XCTAssertTrue(try mounter.isMounted(mounted))
        XCTAssertEqual(system.snapshot, Fixture.image())
        XCTAssertEqual(original, Fixture.diskCopyImage())
        XCTAssertNotNil(system.commands.first { $0.arguments == [
            "-F", "-k", "-t", "macfloppy", "-o", "rdonly,nodev,nosuid,noexec",
            "/dev/disk42", mounted.mountPoint.path
        ] })
        let attach = try XCTUnwrap(system.commands.first { $0.arguments.first == "attach" })
        XCTAssertTrue(attach.arguments.contains("-readonly"))
        XCTAssertTrue(attach.arguments.contains("-nomount"))
        XCTAssertTrue(attach.arguments.contains("-noautofsck"))
        XCTAssertEqual(try Data(contentsOf: mounted.workspace.appendingPathComponent("Snapshot.hfs")), Fixture.image())
        try mounter.unmount(mounted)
        XCTAssertEqual(system.detachedDevices, ["/dev/disk42"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        let ejectedInFinder = try mounter.mount(HFSVolume(data: original))
        system.ejectExternally()
        XCTAssertFalse(try mounter.isMounted(ejectedInFinder))
        try mounter.unmount(ejectedInFinder)
        XCTAssertEqual(system.detachedDevices, ["/dev/disk42"])
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testFailedMountAndMalformedAttachCleanUpOnlyOwnedImage() throws {
        for mode in [FakeMountSystem.Mode.mountFailure, .badAttachmentOutput, .notReadOnly] {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let system = FakeMountSystem(mode: mode)
            XCTAssertThrowsError(try makeMounter(root, system).mount(HFSVolume(data: Fixture.image())))
            XCTAssertEqual(system.detachedDevices, ["/dev/disk42"])
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    func testEjectRefusesReusedDeviceAndRetainsSnapshotOnFailure() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = FakeMountSystem()
        let mounter = makeMounter(root, system)
        let mounted = try mounter.mount(HFSVolume(data: Fixture.image()))
        system.device = "/dev/disk77"
        XCTAssertThrowsError(try mounter.isMounted(mounted))
        XCTAssertThrowsError(try mounter.unmount(mounted))
        XCTAssertTrue(system.detachedDevices.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mounted.workspace.appendingPathComponent("Snapshot.hfs").path))
        system.device = "/dev/disk42"
        system.failDetach = true
        XCTAssertThrowsError(try mounter.unmount(mounted))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mounted.workspace.appendingPathComponent("Snapshot.hfs").path))
        system.failDetach = false
        try mounter.unmount(mounted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mounted.workspace.path))
    }

    func testHelperConnectionFailurePreservesBusySnapshotAndExplainsEnabledExtension() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = FakeMountSystem(mode: .helperFailure)
        system.failDetach = true
        XCTAssertThrowsError(try makeMounter(root, system).mount(HFSVolume(data: Fixture.image()))) {
            let message = String(describing: $0)
            XCTAssertTrue(message.contains("mount failed (69)"))
            XCTAssertTrue(message.contains("helper/XPC connection failed"))
            XCTAssertTrue(message.contains("even when the extension is enabled and signed"))
            XCTAssertTrue(message.contains("Cleanup also failed:"))
            XCTAssertTrue(message.contains("Resource busy"))
            XCTAssertTrue(message.contains("Do not remove it while attached"))
        }
        let workspace = try XCTUnwrap(FileManager.default.contentsOfDirectory(
            at: root, includingPropertiesForKeys: nil).first)
        XCTAssertEqual(try Data(contentsOf: workspace.appendingPathComponent("Snapshot.hfs")), Fixture.image())
        XCTAssertEqual(system.detachedDevices, ["/dev/disk42"])
        XCTAssertFalse(system.commands.contains { $0.arguments.contains("-force") })
    }

    func testContentVerificationFailureRollsBackAndDirtyImagesNeverAttach() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = FakeMountSystem()
        let mounter = ImageMounter(temporaryDirectory: root, run: system.run,
                                   mountInfo: system.mountInfo, verifyContents: { _, _ in
            throw MediaError.message("resource fork mismatch")
        })
        XCTAssertThrowsError(try mounter.mount(HFSVolume(data: Fixture.image()))) {
            XCTAssertTrue(String(describing: $0).contains("resource fork mismatch"))
        }
        XCTAssertEqual(system.detachedDevices, ["/dev/disk42"])
        var dirty = Fixture.image()
        dirty.put16(0, at: 1034)
        let cleanSystem = FakeMountSystem()
        XCTAssertThrowsError(try makeMounter(root, cleanSystem).mount(HFSVolume(data: dirty)))
        XCTAssertTrue(cleanSystem.commands.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testReadBackVerifierDetectsLostForksAndFinderInfo() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = try HFSVolume(data: Fixture.image())
        let exported = root.appendingPathComponent("Export")
        try HFSExport.export(volume, to: exported)
        XCTAssertNoThrow(try MountedImageVerifier.verify(volume, at: exported))
        let file = exported.appendingPathComponent("Read Me")
        XCTAssertEqual(removexattr(file.path, "com.apple.ResourceFork", 0), 0)
        XCTAssertThrowsError(try MountedImageVerifier.verify(volume, at: exported))
        let resource = Fixture.resourceFork
        XCTAssertEqual(resource.withUnsafeBytes {
            setxattr(file.path, "com.apple.ResourceFork", $0.baseAddress, resource.count, 0, 0)
        }, 0)
        XCTAssertEqual(removexattr(file.path, "com.apple.FinderInfo", 0), 0)
        XCTAssertThrowsError(try MountedImageVerifier.verify(volume, at: exported))
    }

    func testOversizedResourceForkRefusedBeforeCreatingSnapshot() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        for size in [262_145, 363_104] {
            let resource = Data((0..<size).map { UInt8($0 % 251) })
            let volume = try HFSVolume(data: Fixture.image(resourceData: resource))
            let entry = try XCTUnwrap(volume.entries.first { $0.name == "Read Me" })
            XCTAssertEqual(try volume.data(for: entry, fork: .resource), resource)
            let system = FakeMountSystem()
            XCTAssertThrowsError(try makeMounter(root, system).mount(volume)) {
                XCTAssertTrue(String(describing: $0).contains("\(size)-byte resource fork"))
                XCTAssertTrue(String(describing: $0).contains("No snapshot was attached"))
            }
            XCTAssertTrue(system.commands.isEmpty)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    func testResourceForkAtMountLimitPassesPreflight() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resource = Data(repeating: 0x5a, count: 262_144)
        let volume = try HFSVolume(data: Fixture.image(resourceData: resource))
        let system = FakeMountSystem()
        let mounter = makeMounter(root, system)
        let mounted = try mounter.mount(volume)
        try mounter.unmount(mounted)
        XCTAssertEqual(system.detachedDevices, ["/dev/disk42"])
    }

    private func makeMounter(_ root: URL, _ system: FakeMountSystem) -> ImageMounter {
        ImageMounter(temporaryDirectory: root, run: system.run, mountInfo: system.mountInfo,
                     verifyContents: { _, _ in })
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }
}

private final class FakeMountSystem: @unchecked Sendable {
    enum Mode { case normal, mountFailure, helperFailure, badAttachmentOutput, notReadOnly }
    struct Command {
        let executable: String
        let arguments: [String]
    }
    let mode: Mode
    var commands: [Command] = []
    var snapshot: Data?
    var device = "/dev/disk42"
    var failDetach = false
    var detachedDevices: [String] = []
    private var attachedPath: String?
    private var mounted = false
    private let lock = NSLock()

    init(mode: Mode = .normal) { self.mode = mode }

    func run(_ executable: String, _ arguments: [String]) throws -> MountCommandResult {
        try lock.withLock {
            commands.append(Command(executable: executable, arguments: arguments))
            func plist(_ value: [String: Any]) throws -> MountCommandResult {
                MountCommandResult(status: 0, output: try PropertyListSerialization.data(fromPropertyList: value, format: .xml, options: 0), diagnostic: "")
            }
            if executable == "/sbin/mount" {
                if mode == .mountFailure { return MountCommandResult(status: 1, output: Data(), diagnostic: "FSKit extension unavailable") }
                if mode == .helperFailure {
                    return MountCommandResult(status: 69, output: Data(),
                                              diagnostic: "Couldn't communicate with a helper application.")
                }
                mounted = true
                return MountCommandResult(status: 0, output: Data(), diagnostic: "")
            }
            guard executable == "/usr/bin/hdiutil" else { throw MediaError.message("Unexpected test command") }
            switch arguments.first {
            case "attach":
                attachedPath = arguments.last
                snapshot = try Data(contentsOf: URL(fileURLWithPath: arguments.last!))
                if mode == .badAttachmentOutput {
                    return try plist(["system-entities": [["dev-entry": "/dev/disk42s1"]]])
                }
                return try plist(["system-entities": [["dev-entry": device]]])
            case "info":
                let images: [[String: Any]] = attachedPath.map {
                    [["image-path": $0, "system-entities": [["dev-entry": device]]]]
                } ?? []
                return try plist(["images": images])
            case "detach":
                XCTAssertEqual(arguments, ["detach", device])
                detachedDevices.append(arguments[1])
                if failDetach { return MountCommandResult(status: 1, output: Data(), diagnostic: "Resource busy") }
                attachedPath = nil
                mounted = false
                return MountCommandResult(status: 0, output: Data(), diagnostic: "")
            default: throw MediaError.message("Unexpected test command")
            }
        }
    }

    func mountInfo(_ point: URL) throws -> ImageMountInfo? {
        lock.withLock {
            mounted ? ImageMountInfo(device: device, type: "macfloppy", readOnly: mode != .notReadOnly) : nil
        }
    }

    func ejectExternally() {
        lock.withLock {
            attachedPath = nil
            mounted = false
        }
    }
}
