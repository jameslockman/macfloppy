import Darwin
import Foundation
import XCTest
import HFSCore
@testable import FloppyIO

final class NativeFinderTests: XCTestCase {
    private let rootFinderInfo = Data([
        0x00, 0x2a, 0x00, 0x05, 0x01, 0x0c, 0x01, 0x74,
        0x01, 0x00, 0x00, 0x5c, 0x02, 0x48, 0x01, 0x00,
        0xff, 0xf8, 0xff, 0xe2, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x36, 0xb7, 0x00, 0x01, 0x5a, 0x95
    ])

    func testConvertedCopyPreservesLargeForkAsOneFileAndEjects() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let resource = Data((0..<363_104).map { UInt8($0 % 251) })
        let source = Fixture.diskCopyImage(sectors: imageWithRootFinderInfo(resource: resource))
        let volume = try HFSVolume(data: source)
        let system = NativeFinderSystem(volume: volume)
        let mounter = makeMounter(root, system)
        let mounted = try mounter.mount(volume)
        XCTAssertTrue(try mounter.isMounted(mounted))
        XCTAssertNotEqual(mounted.contentsURL, mounted.mountPoint)
        let file = mounted.contentsURL.appendingPathComponent("Read Me")
        XCTAssertEqual(try MediaIO.readFile(file), Fixture.dataFork)
        XCTAssertEqual(try MediaIO.readFile(file.appendingPathComponent("..namedfork/rsrc")), resource)
        XCTAssertEqual(source, Fixture.diskCopyImage(sectors: imageWithRootFinderInfo(resource: resource)))
        var info = Data(count: 32)
        let count = info.withUnsafeMutableBytes {
            getxattr(mounted.contentsURL.path, "com.apple.FinderInfo", $0.baseAddress, 32, 0, XATTR_NOFOLLOW)
        }
        XCTAssertEqual(count, 32)
        var normalized = rootFinderInfo
        normalized.replaceSubrange(16..<20, with: Data(repeating: 0, count: 4))
        normalized.replaceSubrange(28..<32, with: Data(repeating: 0, count: 4))
        XCTAssertEqual(info, normalized)
        let archive = try MediaIO.readFile(mounted.mountPoint.appendingPathComponent(MountedImageVerifier.metadataArchiveName))
        let records = try XCTUnwrap(PropertyListSerialization.propertyList(from: archive, format: nil) as? [String: Any])
        let entries = try XCTUnwrap(records["entries"] as? [[String: Any]])
        let originalRoot = try XCTUnwrap(entries.first { $0["id"] as? Int == 2 })
        XCTAssertEqual(originalRoot["finderInfo"] as? Data, rootFinderInfo)
        let originalFile = try XCTUnwrap(entries.first { $0["name"] as? String == "Read Me" })
        let fileInfo = try XCTUnwrap(originalFile["finderInfo"] as? Data)
        XCTAssertEqual(Data(fileInfo[16..<18]), Data([0x7f, 0x21]))
        XCTAssertEqual(Data(fileInfo[28..<32]), Data([0x00, 0x01, 0x5a, 0x95]))
        XCTAssertEqual(getxattr(mounted.mountPoint.path, "com.apple.FinderInfo", nil, 0, 0, XATTR_NOFOLLOW), -1)
        XCTAssertEqual(errno, ENOATTR)
        XCTAssertFalse(system.commands.contains { $0.contains("-F") || $0.contains("-force") })
        XCTAssertTrue(system.commands.contains { $0.contains("HFS+") && $0.contains("UDRO") && $0.contains("NONE") })
        XCTAssertTrue(system.commands.contains { $0.contains("-readonly") && $0.contains("-mountpoint") })
        XCTAssertFalse(system.commands.contains { $0.contains("-nomount") })
        try mounter.unmount(mounted)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testNativeCreationFailureRemovesOnlyPrivateWorkspace() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = NativeFinderSystem(volume: try HFSVolume(data: Fixture.image()))
        system.failCreation = true
        XCTAssertThrowsError(try makeMounter(root, system).mount(system.volume))
        XCTAssertFalse(system.commands.contains { $0.first == "attach" || $0.first == "detach" })
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testNativeMetadataPolicyRejectsArchiveFlagsAndPartialScrollChanges() throws {
        let volume = try HFSVolume(data: imageWithRootFinderInfo(resource: Fixture.resourceFork))
        for mode in 0..<5 {
            let root = try temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: root) }
            let system = NativeFinderSystem(volume: volume)
            system.corruptArchive = mode == 0
            system.corruptFinderFlags = mode == 1
            system.corruptScrollPosition = mode == 2
            system.corruptIconID = mode == 3
            system.corruptPutAwayID = mode == 4
            XCTAssertThrowsError(try makeMounter(root, system).mount(volume)) {
                let message = String(describing: $0)
                XCTAssertTrue(message.contains(mode == 0 ? "metadata archive" : "com.apple.FinderInfo"))
            }
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
        }
    }

    func testAllFinderInfoDifferencesReportedTogether() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let volume = try HFSVolume(data: imageWithRootFinderInfo(resource: Fixture.resourceFork))
        let system = NativeFinderSystem(volume: volume)
        system.corruptFinderFlags = true
        system.corruptFileType = true
        XCTAssertThrowsError(try makeMounter(root, system).mount(volume)) {
            let message = String(describing: $0)
            XCTAssertTrue(message.contains("/Disk Contents. Expected"))
            XCTAssertTrue(message.contains("/Disk Contents/Read Me. Expected"))
            XCTAssertFalse(message.contains("16:"))
        }
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    func testNativeVerificationFailureRetainsBusyImage() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let system = NativeFinderSystem(volume: try HFSVolume(data: Fixture.image()))
        system.corruptMountedFork = true
        system.failDetach = true
        XCTAssertThrowsError(try makeMounter(root, system).mount(system.volume)) {
            XCTAssertTrue(String(describing: $0).contains("resource fork differs"))
            XCTAssertTrue(String(describing: $0).contains("Do not remove it while attached"))
        }
        let snapshot = try XCTUnwrap(system.snapshot)
        XCTAssertTrue(FileManager.default.fileExists(atPath: snapshot.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: snapshot.deletingLastPathComponent()
            .appendingPathComponent("Contents").path))
    }

    func testNativeRoundTripWhenExplicitlyEnabled() throws {
        guard ProcessInfo.processInfo.environment["MACFLOPPY_TEST_NATIVE_MOUNT"] == "1" else {
            throw XCTSkip("Set MACFLOPPY_TEST_NATIVE_MOUNT=1 to create and mount a synthetic private HFS+ image.")
        }
        let resource = Data((0..<363_104).map { UInt8($0 % 251) })
        let volume = try HFSVolume(data: imageWithRootFinderInfo(resource: resource))
        let mounter = ImageMounter()
        let mounted = try mounter.mount(volume)
        do {
            let isMounted = try mounter.isMounted(mounted)
            let actual = try MediaIO.readFile(mounted.contentsURL.appendingPathComponent("Read Me/..namedfork/rsrc"))
            XCTAssertTrue(isMounted)
            XCTAssertEqual(actual, resource)
        } catch {
            try mounter.unmount(mounted)
            throw error
        }
        try mounter.unmount(mounted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mounted.workspace.path))
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("MacFloppy-Native-Test-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        return root
    }

    private func imageWithRootFinderInfo(resource: Data) -> Data {
        var image = Fixture.image(resourceData: resource)
        let body = 3584 + 14 + Fixture.key(parent: 1, name: "Test Disk").count
        image.replaceSubrange((body + 22)..<(body + 54), with: rootFinderInfo)
        let fileBody = 3584 + 14 + Fixture.directory(id: 2, parent: 1, name: "Test Disk").count
            + Fixture.thread(id: 2, parent: 1, name: "Test Disk").count
            + Fixture.key(parent: 2, name: "Read Me").count
        image.put16(0x7f21, at: fileBody + 56)
        image.put32(0x00015a95, at: fileBody + 68)
        return image
    }

    private func makeMounter(_ root: URL, _ system: NativeFinderSystem) -> ImageMounter {
        ImageMounter(temporaryDirectory: root, run: system.run, mountInfo: system.mountInfo,
                     verifyContents: MountedImageVerifier.verify, nativeCopy: true)
    }
}

private final class NativeFinderSystem: @unchecked Sendable {
    let volume: HFSVolume
    var commands: [[String]] = []
    var snapshot: URL?
    var mountPoint: URL?
    var failCreation = false
    var failDetach = false
    var corruptMountedFork = false
    var corruptArchive = false
    var corruptFinderFlags = false
    var corruptScrollPosition = false
    var corruptIconID = false
    var corruptFileType = false
    var corruptPutAwayID = false
    private var attached = false
    private var mounted = false
    private var attachedSnapshot: URL?
    private var readOnly = false

    init(volume: HFSVolume) { self.volume = volume }

    func run(_ executable: String, _ arguments: [String]) throws -> MountCommandResult {
        commands.append(arguments)
        func plist(_ value: [String: Any]) throws -> MountCommandResult {
            MountCommandResult(status: 0, output: try PropertyListSerialization.data(
                fromPropertyList: value, format: .xml, options: 0), diagnostic: "")
        }
        guard executable == "/usr/bin/hdiutil" else { throw MediaError.message("Unexpected test executable") }
        if arguments.first == "attach" {
            let index = try XCTUnwrap(arguments.firstIndex(of: "-mountpoint"))
            let point = URL(fileURLWithPath: arguments[index + 1])
            let contents = point.deletingLastPathComponent().appendingPathComponent("FakeContents")
            XCTAssertEqual(rmdir(point.path), 0)
            try FileManager.default.moveItem(at: contents, to: point)
            if removexattr(point.path, "com.apple.FinderInfo", XATTR_NOFOLLOW) != 0 {
                XCTAssertEqual(errno, ENOATTR)
            }
            readOnly = arguments.contains("-readonly")
            var info = try volume.entry(id: 2).finderInfo
            info.replaceSubrange(16..<20, with: Data(repeating: 0, count: 4))
            info.replaceSubrange(28..<32, with: Data(repeating: 0, count: 4))
            if corruptFinderFlags { info[8] ^= 0x20 }
            if corruptScrollPosition { info[16] = 0x7f }
            let originalRoot = point.appendingPathComponent("Disk Contents")
            XCTAssertEqual(info.withUnsafeBytes {
                setxattr(originalRoot.path, "com.apple.FinderInfo", $0.baseAddress, info.count, 0, XATTR_NOFOLLOW)
            }, 0)
            var fileInfo = try volume.entry(id: 16).finderInfo
            fileInfo.replaceSubrange(16..<18, with: Data(repeating: 0, count: 2))
            fileInfo.replaceSubrange(28..<32, with: Data(repeating: 0, count: 4))
            if corruptIconID { fileInfo[16] = 0x55 }
            if corruptFileType { fileInfo[0] ^= 0xff }
            if corruptPutAwayID { fileInfo[28] = 0x7f }
            let file = point.appendingPathComponent("Disk Contents/Read Me")
            XCTAssertEqual(fileInfo.withUnsafeBytes {
                setxattr(file.path, "com.apple.FinderInfo", $0.baseAddress, fileInfo.count, 0, XATTR_NOFOLLOW)
            }, 0)
            if corruptArchive {
                let archive = point.appendingPathComponent(MountedImageVerifier.metadataArchiveName)
                let data = try MediaIO.readFile(archive)
                var records = try XCTUnwrap(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
                var entries = try XCTUnwrap(records["entries"] as? [[String: Any]])
                entries[0]["finderInfo"] = Data(repeating: 0xff, count: 32)
                records["entries"] = entries
                try PropertyListSerialization.data(fromPropertyList: records, format: .binary, options: 0).write(to: archive)
            }
            if corruptMountedFork, readOnly {
                let file = point.appendingPathComponent("Disk Contents/Read Me")
                var byte: UInt8 = 0xff
                XCTAssertEqual(setxattr(file.path, "com.apple.ResourceFork", &byte, 1, 0, 0), 0)
            }
            mountPoint = point
            mounted = true
            attached = true
            attachedSnapshot = URL(fileURLWithPath: try XCTUnwrap(arguments.last))
            return try plist(["system-entities": [["dev-entry": "/dev/disk42"]]])
        }
        switch arguments.first {
        case "create":
            if failCreation { return MountCommandResult(status: 1, output: Data(), diagnostic: "Synthetic creation failure") }
            snapshot = URL(fileURLWithPath: try XCTUnwrap(arguments.last))
            let index = try XCTUnwrap(arguments.firstIndex(of: "-srcfolder"))
            let staged = URL(fileURLWithPath: arguments[index + 1])
            try FileManager.default.copyItem(at: staged, to: staged.deletingLastPathComponent()
                .appendingPathComponent("FakeContents"))
            try MediaIO.create(Data("synthetic DMG".utf8), at: XCTUnwrap(snapshot))
            return MountCommandResult(status: 0, output: Data(), diagnostic: "")
        case "info":
            let images: [[String: Any]] = attached ? [
                ["image-path": try XCTUnwrap(attachedSnapshot).path,
                 "system-entities": [["dev-entry": "/dev/disk42"]]]
            ] : []
            return try plist(["images": images])
        case "detach":
            XCTAssertEqual(arguments, ["detach", "/dev/disk42"])
            if failDetach, readOnly { return MountCommandResult(status: 16, output: Data(), diagnostic: "Resource busy") }
            if let mountPoint {
                try FileManager.default.removeItem(at: mountPoint)
            }
            attached = false
            mounted = false
            return MountCommandResult(status: 0, output: Data(), diagnostic: "")
        default: throw MediaError.message("Unexpected test command")
        }
    }

    func mountInfo(_ point: URL) throws -> ImageMountInfo? {
        mounted && point == mountPoint ? ImageMountInfo(device: "/dev/disk42", type: "hfs", readOnly: readOnly) : nil
    }
}
