import Darwin
import Foundation
import HFSCore

public struct MountedImage: Sendable {
    public let mountPoint: URL
    public let contentsURL: URL
    public let device: String
    let workspace: URL
}

struct MountCommandResult: Sendable {
    let status: Int32
    let output: Data
    let diagnostic: String
}

struct ImageMountInfo: Sendable {
    let device: String
    let type: String
    let readOnly: Bool
}

public struct ImageMounter: Sendable {
    private static let contentsDirectoryName = "Disk Contents"
    // The current FSKit xattr route cannot transfer larger forks or read them by offset.
    static let maximumResourceForkSize = 262_144
    private let temporaryDirectory: URL
    private let run: @Sendable (String, [String]) throws -> MountCommandResult
    private let mountInfo: @Sendable (URL) throws -> ImageMountInfo?
    private let verifyContents: @Sendable (HFSVolume, URL) throws -> Void
    private let nativeCopy: Bool
    private var snapshotName: String { nativeCopy ? "FinderCopy.dmg" : "Snapshot.hfs" }
    private var filesystemType: String { nativeCopy ? "hfs" : "macfloppy" }

    public init() {
        self.init(temporaryDirectory: FileManager.default.temporaryDirectory,
                  run: Self.runCommand, mountInfo: Self.systemMountInfo,
                  verifyContents: MountedImageVerifier.verify, nativeCopy: true)
    }

    init(temporaryDirectory: URL,
         run: @escaping @Sendable (String, [String]) throws -> MountCommandResult,
         mountInfo: @escaping @Sendable (URL) throws -> ImageMountInfo?,
         verifyContents: @escaping @Sendable (HFSVolume, URL) throws -> Void,
         nativeCopy: Bool = false) {
        self.temporaryDirectory = temporaryDirectory
        self.run = run
        self.mountInfo = mountInfo
        self.verifyContents = verifyContents
        self.nativeCopy = nativeCopy
    }

    public func mount(_ volume: HFSVolume) throws -> MountedImage {
        guard volume.sectorData.count == MediaIO.floppySize else {
            throw MediaError.message("Finder mounting requires a 1.44 MB HFS image; other sizes can still be exported")
        }
        guard volume.cleanlyUnmounted else {
            throw MediaError.message("Mount refused: image was not cleanly unmounted. Use read-only export for recovery; no repair will be run.")
        }
        if !nativeCopy, let entry = volume.entries.first(where: { $0.resourceSize > Self.maximumResourceForkSize }) {
            throw MediaError.message("Mount refused: \(entry.name) has a \(entry.resourceSize)-byte resource fork. The current FSKit mounting path supports resource forks up to 262,144 bytes (256 KiB); larger forks cannot be read back intact. Use Export to preserve both forks. No snapshot was attached.")
        }
        let workspace = temporaryDirectory.appendingPathComponent("MacFloppy-Mount-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false,
                                                 attributes: [.posixPermissions: 0o700])
        let mountPoint = workspace.appendingPathComponent("Volume", isDirectory: true)
        let contentsURL = nativeCopy
            ? mountPoint.appendingPathComponent(Self.contentsDirectoryName, isDirectory: true) : mountPoint
        let snapshot = workspace.appendingPathComponent(snapshotName)
        var attachmentAttempted = false
        do {
            try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: false)
            if nativeCopy {
                let contents = workspace.appendingPathComponent("Contents", isDirectory: true)
                try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: false)
                // hdiutil replaces volume-root metadata; an ordinary child retains the original root's FinderInfo.
                let originalRoot = contents.appendingPathComponent(Self.contentsDirectoryName, isDirectory: true)
                try HFSExport.export(volume, to: originalRoot)
                try verifyContents(volume, originalRoot)
                try MountedImageVerifier.createMetadataArchive(volume,
                    at: contents.appendingPathComponent(MountedImageVerifier.metadataArchiveName))
                _ = try checked("/usr/bin/hdiutil", [
                    "create", "-srcfolder", contents.path, "-fs", "HFS+", "-layout", "NONE",
                    "-volname", volume.volumeName, "-format", "UDRO", "-nospotlight", snapshot.path
                ])
                try Self.removeContents(workspace)
            } else {
                // Both raw and DC42 inputs use a validated, private copy; never attach the original.
                try MediaIO.create(volume.sectorData, at: snapshot)
            }
            attachmentAttempted = true
            var attachArguments = ["attach", "-readonly", "-noautofsck", "-plist"]
            if nativeCopy {
                attachArguments += ["-mount", "required", "-mountpoint", mountPoint.path, "-noautoopen"]
            } else {
                attachArguments += ["-nomount", "-imagekey", "diskimage-class=CRawDiskImage"]
            }
            let attached = try checked("/usr/bin/hdiutil", attachArguments + [snapshot.path])
            let device = try Self.wholeDevice(in: attached)
            if !nativeCopy {
                _ = try checked("/sbin/mount", [
                    "-F", "-k", "-t", filesystemType, "-o", "rdonly,nodev,nosuid,noexec",
                    device, mountPoint.path
                ])
            }
            guard let actual = try mountInfo(mountPoint),
                  actual.device == device, actual.type == filesystemType, actual.readOnly else {
                throw MediaError.message("Mount did not produce the expected read-only \(filesystemType) filesystem")
            }
            if nativeCopy {
                try MountedImageVerifier.verifyNativeCopy(volume, at: contentsURL,
                    archive: mountPoint.appendingPathComponent(MountedImageVerifier.metadataArchiveName))
            } else {
                try verifyContents(volume, contentsURL)
            }
            return MountedImage(mountPoint: mountPoint, contentsURL: contentsURL, device: device, workspace: workspace)
        } catch {
            let original = error
            do {
                if attachmentAttempted {
                    try release(workspace: workspace, expectedDevice: nil)
                } else {
                    try Self.removeWorkspace(workspace, snapshotName: snapshotName)
                }
            } catch {
                throw MediaError.message("\(original)\nCleanup also failed: \(error)\nPrivate snapshot retained at \(workspace.path). Do not remove it while attached.")
            }
            throw original
        }
    }

    public func unmount(_ image: MountedImage) throws {
        try release(workspace: image.workspace, expectedDevice: image.device)
    }

    public func isMounted(_ image: MountedImage) throws -> Bool {
        let snapshot = image.workspace.appendingPathComponent(snapshotName)
        let device = try attachedDevice(for: snapshot)
        guard device == nil || device == image.device else {
            throw MediaError.message("Attached device identity changed")
        }
        guard let actual = try mountInfo(image.mountPoint) else { return false }
        guard device == image.device, actual.device == image.device,
              actual.type == filesystemType, actual.readOnly else {
            throw MediaError.message("The tracked read-only image no longer owns its mount point")
        }
        return true
    }

    private func release(workspace: URL, expectedDevice: String?) throws {
        try releaseAttachment(workspace: workspace, expectedDevice: expectedDevice, imageName: snapshotName)
        let mountPoint = workspace.appendingPathComponent("Volume", isDirectory: true)
        guard try mountInfo(mountPoint) == nil else {
            throw MediaError.message("Mount point is still in use; private snapshot retained")
        }
        try Self.removeWorkspace(workspace, snapshotName: snapshotName)
    }

    private func releaseAttachment(workspace: URL, expectedDevice: String?, imageName: String) throws {
        let snapshot = workspace.appendingPathComponent(imageName)
        let mountPoint = workspace.appendingPathComponent("Volume", isDirectory: true)
        if let device = try attachedDevice(for: snapshot) {
            guard expectedDevice == nil || expectedDevice == device else {
                throw MediaError.message("Attached device identity changed; refusing to detach another device")
            }
            if let actual = try mountInfo(mountPoint) {
                guard actual.device == device, actual.type == filesystemType else {
                    throw MediaError.message("Mount point belongs to a different filesystem; refusing to detach it")
                }
            }
            _ = try checked("/usr/bin/hdiutil", ["detach", device])
            guard try attachedDevice(for: snapshot) == nil else {
                throw MediaError.message("The private snapshot is still attached after eject")
            }
            guard try mountInfo(mountPoint) == nil else {
                throw MediaError.message("The private conversion mount point is still in use after eject")
            }
        }
    }

    private func attachedDevice(for snapshot: URL) throws -> String? {
        let data = try checked("/usr/bin/hdiutil", ["info", "-plist"])
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let images = plist["images"] as? [[String: Any]] else {
            throw MediaError.message("Cannot verify attached image ownership")
        }
        let expected = snapshot.resolvingSymlinksInPath().standardizedFileURL
        let matches = images.filter {
            guard let path = $0["image-path"] as? String else { return false }
            return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL == expected
        }
        guard matches.count <= 1 else { throw MediaError.message("Private snapshot has multiple attachments; automatic cleanup refused") }
        guard let image = matches.first else { return nil }
        return try Self.wholeDevice(in: PropertyListSerialization.data(fromPropertyList: image, format: .xml, options: 0))
    }

    private static func wholeDevice(in data: Data) throws -> String {
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw MediaError.message("hdiutil did not return a valid attachment property list")
        }
        let devices = entities.compactMap { $0["dev-entry"] as? String }.filter {
            $0.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil
        }
        guard devices.count == 1, let device = devices.first else {
            throw MediaError.message("Cannot identify exactly one whole virtual disk; no disk number will be guessed")
        }
        return device
    }

    private func checked(_ executable: String, _ arguments: [String]) throws -> Data {
        let result = try run(executable, arguments)
        guard result.status == 0 else {
            let message = result.diagnostic.isEmpty
                ? String(decoding: result.output, as: UTF8.self) : result.diagnostic
            let hint: String
            if executable != "/sbin/mount" || nativeCopy {
                hint = ""
            } else if message.localizedCaseInsensitiveContains("helper application")
                        || message.contains("NSCocoaErrorDomain Code=4099") {
                hint = "\nThe FSKit extension's helper/XPC connection failed. This can happen even when the extension is enabled and signed. Inspect MacFloppyFS launch or crash diagnostics before changing signing or security settings. No privilege escalation or security changes were attempted."
            } else {
                hint = "\nMounting requires an enabled, authorized MacFloppy File System Extension. No privilege escalation or security changes were attempted."
            }
            throw MediaError.message("\(URL(fileURLWithPath: executable).lastPathComponent) failed (\(result.status)): \(message)\(hint)")
        }
        return result.output
    }

    private static func removeContents(_ workspace: URL) throws {
        let contents = workspace.appendingPathComponent("Contents", isDirectory: true)
        var status = stat()
        guard lstat(contents.path, &status) == 0 else {
            if errno == ENOENT { return }
            throw MediaIO.posix("inspect private conversion contents")
        }
        guard status.st_mode & S_IFMT == S_IFDIR, try systemMountInfo(contents) == nil else {
            throw MediaError.message("Conversion contents are not an ordinary private directory; cleanup refused")
        }
        // Only the generated export tree, never the mount point or source image.
        try FileManager.default.removeItem(at: contents)
    }

    private static func removeWorkspace(_ workspace: URL, snapshotName: String) throws {
        // Never recursively delete a mount point, even when cleanup follows an error.
        let mountPoint = workspace.appendingPathComponent("Volume")
        if rmdir(mountPoint.path) != 0, errno != ENOENT { throw MediaIO.posix("remove empty mount point") }
        try removeContents(workspace)
        let snapshot = workspace.appendingPathComponent(snapshotName)
        if unlink(snapshot.path) != 0, errno != ENOENT { throw MediaIO.posix("remove private snapshot") }
        guard rmdir(workspace.path) == 0 else { throw MediaIO.posix("remove empty mount workspace") }
    }

    private static func systemMountInfo(_ url: URL) throws -> ImageMountInfo? {
        var info = statfs()
        guard statfs(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw MediaIO.posix("inspect mount point")
        }
        func string<T>(_ value: T) -> String {
            withUnsafeBytes(of: value) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        }
        let actualPath = URL(fileURLWithPath: string(info.f_mntonname)).resolvingSymlinksInPath().standardizedFileURL
        guard actualPath == url.resolvingSymlinksInPath().standardizedFileURL else { return nil }
        return ImageMountInfo(device: string(info.f_mntfromname), type: string(info.f_fstypename),
                              readOnly: info.f_flags & UInt32(MNT_RDONLY) != 0)
    }

    private static func runCommand(_ executable: String, _ arguments: [String]) throws -> MountCommandResult {
        guard let output = tmpfile() else { throw MediaIO.posix("create anonymous command output") }
        defer { fclose(output) }
        guard let diagnostic = tmpfile() else { throw MediaIO.posix("create anonymous command diagnostics") }
        defer { fclose(diagnostic) }
        let outputHandle = FileHandle(fileDescriptor: fileno(output), closeOnDealloc: false)
        let diagnosticHandle = FileHandle(fileDescriptor: fileno(diagnostic), closeOnDealloc: false)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = outputHandle
        process.standardError = diagnosticHandle
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        try process.run()
        if finished.wait(timeout: .now() + 60) == .timedOut {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 5) == .timedOut {
                if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                process.waitUntilExit()
            }
            throw MediaError.message("\(executable) timed out after 60 seconds")
        }
        try outputHandle.seek(toOffset: 0)
        try diagnosticHandle.seek(toOffset: 0)
        return MountCommandResult(status: process.terminationStatus,
                                  output: try outputHandle.readToEnd() ?? Data(),
                                  diagnostic: String(decoding: try diagnosticHandle.readToEnd() ?? Data(), as: UTF8.self))
    }
}

enum MountedImageVerifier {
    private struct FinderInfoMismatch: Error {
        let message: String
    }

    static let metadataArchiveName = "Original Finder Metadata.plist"

    private static func metadataRecords(_ volume: HFSVolume) -> [String: Any] {
        ["version": 1, "volumeName": volume.volumeName,
         "nativeNormalization": ["directoryScrollPositionOffsets": [16, 17, 18, 19],
                                 "fileLegacyIconIDOffsets": [16, 17],
                                 "sourceVolumePutAwayFolderIDOffsets": [28, 29, 30, 31]],
         "entries": volume.entries.map {
            ["id": $0.id, "parentID": $0.parentID, "name": $0.name,
             "directory": $0.isDirectory, "finderInfo": $0.finderInfo] as [String: Any]
        }]
    }

    static func createMetadataArchive(_ volume: HFSVolume, at path: URL) throws {
        let data = try PropertyListSerialization.data(fromPropertyList: metadataRecords(volume),
                                                      format: .binary, options: 0)
        try MediaIO.create(data, at: path)
    }

    static func verifyNativeCopy(_ volume: HFSVolume, at root: URL, archive: URL) throws {
        let data = try MediaIO.readFile(archive)
        guard let records = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              NSDictionary(dictionary: records).isEqual(to: metadataRecords(volume)) else {
            throw MediaError.message("Original Finder metadata archive differs from the HFS source")
        }
        try verify(volume, at: root, allowNativeNormalization: true)
    }

    static func verify(_ volume: HFSVolume, at root: URL) throws {
        try verify(volume, at: root, allowNativeNormalization: false)
    }

    private static func verify(_ volume: HFSVolume, at root: URL, allowNativeNormalization: Bool) throws {
        var metadataDifferences: [String] = []
        try visitEntries(volume, at: root) { entry, path in
            if !entry.isDirectory {
                guard try MediaIO.readFile(path) == volume.data(for: entry) else {
                    throw MediaError.message("Mounted data fork differs: \(entry.name)")
                }
                if entry.resourceSize > 0 {
                    let resource = try MediaIO.readFile(path.appendingPathComponent("..namedfork/rsrc"))
                    guard resource == (try volume.data(for: entry, fork: .resource)) else {
                        throw MediaError.message("Mounted resource fork differs: \(entry.name)")
                    }
                }
            }
            do {
                try verifyAttribute("com.apple.FinderInfo", expected: entry.finderInfo, at: path,
                                    allowedZeroRanges: allowNativeNormalization
                                        ? [entry.isDirectory ? (16..<20) : (16..<18), 28..<32] : [])
            } catch let difference as FinderInfoMismatch {
                metadataDifferences.append(difference.message)
            }
        }
        guard metadataDifferences.isEmpty else {
            throw MediaError.message(metadataDifferences.joined(separator: "\n"))
        }
    }

    private static func visitEntries(_ volume: HFSVolume, at root: URL,
                                     action: (HFSEntry, URL) throws -> Void) throws {
        var directories: [UInt32: URL] = [2: root]
        var pending = volume.entries
        while !pending.isEmpty {
            let ready = pending.filter { $0.id == 2 || directories[$0.parentID] != nil }
            guard !ready.isEmpty else { throw MediaError.message("Cannot verify mounted catalog hierarchy") }
            for entry in ready {
                let path: URL
                if entry.id == 2 {
                    path = root
                } else {
                    guard let parent = directories[entry.parentID], entry.name != ".", entry.name != ".." else {
                        throw MediaError.message("Unsafe mounted filename")
                    }
                    path = parent.appendingPathComponent(entry.name.replacingOccurrences(of: "/", with: ":"))
                }
                if entry.isDirectory {
                    var status = stat()
                    guard lstat(path.path, &status) == 0 else { throw MediaIO.posix("inspect mounted directory") }
                    guard status.st_mode & S_IFMT == S_IFDIR else {
                        throw MediaError.message("Mounted directory is missing: \(entry.name)")
                    }
                    directories[entry.id] = path
                }
                try action(entry, path)
            }
            let ids = Set(ready.map(\.id))
            pending.removeAll { ids.contains($0.id) }
        }
    }

    private static func verifyAttribute(_ name: String, expected: Data, at path: URL,
                                        allowedZeroRanges: [Range<Int>] = []) throws {
        var data = Data(count: expected.count)
        let count = data.withUnsafeMutableBytes { getxattr(path.path, name, $0.baseAddress, expected.count, 0, XATTR_NOFOLLOW) }
        let attributeError = errno
        var comparison = expected
        // Only archive-verified records may zero the explicitly approved legacy fields.
        if expected.count == 32 {
            for range in allowedZeroRanges where data[range].allSatisfy({ $0 == 0 }) {
                comparison.replaceSubrange(range, with: Data(repeating: 0, count: range.count))
            }
        }
        // macOS may represent an all-zero FinderInfo record by omitting the xattr.
        if count < 0, attributeError == ENOATTR, name == "com.apple.FinderInfo", comparison.allSatisfy({ $0 == 0 }) { return }
        guard count >= 0 else {
            errno = attributeError
            throw MediaIO.posix("read mounted \(name) at \(path.path)")
        }
        guard count == expected.count, data == comparison else {
            let differences = zip(comparison, data).enumerated().compactMap { offset, bytes -> String? in
                guard bytes.0 != bytes.1 else { return nil }
                return "\(offset): \(String(format: "%02x", bytes.0)) -> \(String(format: "%02x", bytes.1))"
            }.joined(separator: ", ")
            throw FinderInfoMismatch(message: "Mounted \(name) differs at \(path.path). Expected \(expected.count) bytes, read \(count). Unexpected byte offsets (required native -> mounted): \(differences)")
        }
    }
}
