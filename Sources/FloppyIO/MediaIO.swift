import Foundation
import Darwin
import HFSCore

public enum MediaError: Error, CustomStringConvertible {
    case message(String)
    public var description: String {
        switch self { case .message(let message): message }
    }
}

public enum MediaIO {
    public static let floppySize = 1_474_560

    public static func readImage(_ url: URL) throws -> Data {
        try readFile(url, minimumSize: 2048)
    }

    public static func readFile(_ url: URL, minimumSize: Int = 0) throws -> Data {
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw posix("open image") }
        defer { close(fd) }
        var status = stat()
        guard fstat(fd, &status) == 0 else { throw posix("inspect image") }
        guard status.st_mode & S_IFMT == S_IFREG, status.st_size >= minimumSize,
              status.st_size <= HFSVolume.maximumImageSize else {
            throw MediaError.message("Expected a regular file of \(minimumSize) bytes to 32 MiB, not a device or symlink")
        }
        return try read(fd, count: Int(status.st_size))
    }

    public static func create(_ data: Data, at url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posix("create output (must not already exist)") }
        defer { close(fd) }
        do {
            try write(data, to: fd)
            guard fsync(fd) == 0 else { throw posix("flush output") }
        } catch {
            let failure = error
            if unlink(url.path) != 0 {
                throw MediaError.message("\(failure); also failed to remove incomplete output \(url.path)")
            }
            throw failure
        }
    }

    public static func capture(device: String, to output: URL) throws {
        let identity = try DeviceIdentity.inspect(device)
        let fd = try identity.openDevice(writable: false)
        defer { close(fd) }
        let data = try read(fd, count: floppySize)
        try create(data, at: output)
    }

    public static func readFloppy(device: String) throws -> Data {
        let identity = try DeviceIdentity.inspect(device)
        let fd = try identity.openDevice(writable: false)
        defer { close(fd) }
        let image = try read(fd, count: floppySize)
        guard try DeviceIdentity.inspect(device) == identity else {
            throw MediaError.message("Device changed while reading; snapshot refused.")
        }
        return image
    }

    public static func validateFloppySave(_ image: Data, original: Data) throws {
        guard image.count == floppySize, original.count == floppySize else {
            throw MediaError.message("Physical saves require exact 1.44 MB raw images.")
        }
        let volume = try HFSVolume(data: image)
        guard volume.fileSystem == .hfs, volume.imageFormat == .raw, volume.cleanlyUnmounted else {
            throw MediaError.message("Physical saves require a clean raw HFS image.")
        }
    }

    public static func saveFloppy(_ image: Data, device: String, original: Data) throws {
        try validateFloppySave(image, original: original)
        let identity = try DeviceIdentity.inspect(device)
        let fd = try identity.openDevice(writable: true)
        defer { close(fd) }
        try saveFloppyContents(image, to: fd, replacing: original) {
            try DeviceIdentity.inspect(device) == identity
        }
    }

    public static func writeFloppyWithoutBackup(_ image: Data, device: String) throws {
        try validateFloppySave(image, original: image)
        let identity = try DeviceIdentity.inspect(device)
        guard identity.isFloppyController else {
            throw MediaError.message("Refused: device is not identified as a USB floppy controller.")
        }
        let fd = try identity.openDevice(writable: true)
        defer { close(fd) }
        try writeFloppyContentsWithoutBackup(image, to: fd) {
            try DeviceIdentity.inspect(device) == identity
        }
    }

    public static func checkFloppyWriteTarget(_ device: String) throws {
        let identity = try DeviceIdentity.inspect(device)
        guard identity.isFloppyController else {
            throw MediaError.message("Refused: device is not identified as a USB floppy controller.")
        }
        guard identity.writable else { throw MediaError.message("Device is write protected.") }
    }

    static func writeFloppyContentsWithoutBackup(_ image: Data, to fd: Int32,
                                                recheckIdentity: () throws -> Bool) throws {
        try validateFloppySave(image, original: image)
        guard try recheckIdentity() else {
            throw MediaError.message("Device changed before writing. No write performed.")
        }
        do {
            try write(image, to: fd)
            guard fsync(fd) == 0 else { throw posix("flush device") }
            guard try read(fd, count: floppySize) == image else {
                throw MediaError.message("Device read-back did not match the image.")
            }
        } catch {
            throw MediaError.message("Disk write failed; the floppy may be partially written. No backup was created. \(error)")
        }
    }

    static func saveFloppyContents(_ image: Data, to fd: Int32, replacing original: Data,
                                  recheckIdentity: () throws -> Bool) throws {
        try validateFloppySave(image, original: original)
        guard try read(fd, count: floppySize) == original,
              try recheckIdentity() else {
            throw MediaError.message("The floppy changed or was replaced. No write performed; save an image instead.")
        }
        do {
            try write(image, to: fd)
            guard fsync(fd) == 0 else { throw posix("flush device") }
            guard try read(fd, count: floppySize) == image else {
                throw MediaError.message("Device read-back did not match the edited image.")
            }
        } catch {
            throw MediaError.message("Disk save failed; the floppy may be partially written. Keep the original backup. \(error)")
        }
    }

    /// CLI restore requires explicit device confirmation and a backup before any write.
    public static func restore(image: URL, device: String, confirmation: String, backup: URL) throws {
        guard confirmation == device else {
            throw MediaError.message("--confirm-erase must exactly match the --device path")
        }
        let data = try readImage(image)
        guard data.count == floppySize else { throw MediaError.message("Restore requires an exact 1.44 MB raw image") }
        let volume = try HFSVolume(data: data)
        guard volume.cleanlyUnmounted else { throw MediaError.message("Restore requires a cleanly unmounted HFS image") }
        let identity = try DeviceIdentity.inspect(device)
        let fd = try identity.openDevice(writable: true)
        defer { close(fd) }
        let original = try read(fd, count: floppySize)
        try create(original, at: backup)
        // Fail before writing if the media or public device identity changed while backing it up.
        let current = try DeviceIdentity.inspect(device)
        guard identity == current, try read(fd, count: floppySize) == original else {
            throw MediaError.message("Device or medium changed during backup; no write performed")
        }
        do {
            try write(data, to: fd)
            guard fsync(fd) == 0 else { throw posix("flush device") }
            guard try read(fd, count: floppySize) == data else {
                throw MediaError.message("Device read-back did not match the image")
            }
        } catch {
            throw MediaError.message("RESTORE FAILED: disk may be partially written. Original backup: \(backup.path). \(error)")
        }
    }

    static func read(_ fd: Int32, count: Int) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < count {
                let result = pread(fd, base.advanced(by: offset), count - offset, off_t(offset))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw posix("read")
                }
                guard result > 0 else { throw MediaError.message("Unexpected end of media at byte \(offset)") }
                offset += result
            }
        }
        return data
    }

    static func write(_ data: Data, to fd: Int32) throws {
        try data.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            var offset = 0
            while offset < data.count {
                let result = pwrite(fd, base.advanced(by: offset), data.count - offset, off_t(offset))
                if result < 0 {
                    if errno == EINTR { continue }
                    throw posix("write")
                }
                guard result > 0 else { throw MediaError.message("Zero-length write at byte \(offset)") }
                offset += result
            }
        }
    }

    static func posix(_ operation: String) -> MediaError {
        MediaError.message("\(operation): \(String(cString: strerror(errno)))")
    }
}

struct DeviceIdentity: Equatable {
    let path: String
    let deviceNumber: dev_t
    let mediaUUID: String?
    let writable: Bool
    let isFloppyController: Bool

    static func inspect(_ path: String) throws -> DeviceIdentity {
        guard path.range(of: #"^/dev/disk[0-9]+$"#, options: .regularExpression) != nil else {
            throw MediaError.message("Use an exact whole-disk /dev/diskN path (no raw aliases, partitions or symlinks)")
        }
        let info = try diskutil(["info", "-plist", path])
        guard info["WholeDisk"] as? Bool == true,
              info["Internal"] as? Bool == false,
              info["BusProtocol"] as? String == "USB",
              info["RemovableMedia"] as? Bool == true,
              (info["TotalSize"] as? NSNumber)?.intValue == MediaIO.floppySize,
              info["DeviceNode"] as? String == path,
              info["Mounted"] as? Bool != true else {
            throw MediaError.message("Refused: device must be an external, removable USB whole disk of exactly 1.44 MB, unmounted")
        }
        let listing = try diskutil(["list", "-plist", path])
        guard let disks = listing["AllDisksAndPartitions"] as? [[String: Any]], disks.count == 1,
              let disk = disks.first, let identifier = disk["DeviceIdentifier"] as? String,
              "/dev/" + identifier == path else {
            throw MediaError.message("Cannot verify whole-disk mount state")
        }
        let partitions = disk["Partitions"] as? [[String: Any]] ?? []
        for partition in partitions {
            guard let id = partition["DeviceIdentifier"] as? String else {
                throw MediaError.message("Cannot identify a device partition")
            }
            let details = try diskutil(["info", "-plist", "/dev/" + id])
            guard details["Mounted"] as? Bool == false else {
                throw MediaError.message("Unmount all volumes with diskutil unmountDisk \(path) before accessing media")
            }
        }
        var status = stat()
        guard lstat(path, &status) == 0 else { throw MediaIO.posix("inspect device node") }
        guard status.st_mode & S_IFMT == S_IFBLK else { throw MediaError.message("Not a block device") }
        return DeviceIdentity(path: path, deviceNumber: status.st_rdev,
                              mediaUUID: info["MediaUUID"] as? String,
                              writable: info["Writable"] as? Bool == true,
                              isFloppyController: (info["MediaName"] as? String)?
                                .uppercased().contains("FDC") == true)
    }

    func openDevice(writable: Bool) throws -> Int32 {
        guard !writable || self.writable else { throw MediaError.message("Device is write protected") }
        let fd = open(path, (writable ? O_RDWR | O_EXLOCK : O_RDONLY | O_SHLOCK) | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw MediaIO.posix("open device (permission or exclusive access may be required)") }
        var status = stat()
        guard fstat(fd, &status) == 0, status.st_mode & S_IFMT == S_IFBLK,
              status.st_rdev == deviceNumber else {
            close(fd)
            throw MediaError.message("Device identity changed before open")
        }
        guard fcntl(fd, F_NOCACHE, 1) == 0 else {
            let error = MediaIO.posix("disable device cache for sector I/O")
            close(fd)
            throw error
        }
        return fd
    }

    private static func diskutil(_ arguments: [String]) throws -> [String: Any] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        // Inherit stderr rather than hiding diskutil diagnostics.
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw MediaError.message("diskutil failed (\(process.terminationStatus))") }
        guard let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else {
            throw MediaError.message("Invalid diskutil property list")
        }
        return plist
    }
}
