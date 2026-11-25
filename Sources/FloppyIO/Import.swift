import Foundation
import Darwin
import HFSCore

public enum HFSImport {
    public static func readFiles(_ urls: [URL], maximumTotalBytes: Int = HFSVolume.maximumImageSize) throws -> [HFSFileToImport] {
        guard !urls.isEmpty, maximumTotalBytes >= 0, maximumTotalBytes <= HFSVolume.maximumImageSize else {
            throw MediaError.message("Choose at least one regular file within the image-size limit")
        }
        var remaining = maximumTotalBytes
        var files: [HFSFileToImport] = []
        for url in urls {
            guard url.isFileURL else { throw MediaError.message("Only local file URLs can be imported") }
            var selected = stat()
            guard lstat(url.path, &selected) == 0 else { throw MediaIO.posix("inspect import source") }
            guard selected.st_mode & S_IFMT == S_IFREG else {
                throw MediaError.message("Import supports regular files only, not folders, app bundles, devices or symbolic links: \(url.lastPathComponent)")
            }
            let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
            guard fd >= 0 else { throw MediaIO.posix("open import source") }
            defer { close(fd) }
            var before = stat()
            guard fstat(fd, &before) == 0 else { throw MediaIO.posix("inspect opened import source") }
            guard before.st_mode & S_IFMT == S_IFREG, before.st_dev == selected.st_dev,
                  before.st_ino == selected.st_ino, before.st_size >= 0, before.st_size <= remaining else {
                throw MediaError.message("Import source changed identity or its data fork exceeds image capacity: \(url.lastPathComponent)")
            }
            let data = try MediaIO.read(fd, count: Int(before.st_size))
            remaining -= data.count
            let resource = try attribute("com.apple.ResourceFork", fd: fd, maximumSize: remaining) ?? Data()
            remaining -= resource.count
            let info = try attribute("com.apple.FinderInfo", fd: fd, maximumSize: 32)
                ?? Data(repeating: 0, count: 32)
            guard info.count == 32 else { throw MediaError.message("FinderInfo must contain exactly 32 bytes") }
            var after = stat()
            var current = stat()
            guard fstat(fd, &after) == 0, lstat(url.path, &current) == 0 else {
                throw MediaIO.posix("recheck import source")
            }
            guard before.st_size == after.st_size, before.st_flags == after.st_flags,
                  before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
                  before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
                  before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
                  before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec,
                  current.st_dev == before.st_dev, current.st_ino == before.st_ino,
                  current.st_mode & S_IFMT == S_IFREG else {
                throw MediaError.message("Import source changed while reading; no image saved: \(url.lastPathComponent)")
            }
            files.append(HFSFileToImport(
                name: url.lastPathComponent.replacingOccurrences(of: ":", with: "/"),
                dataFork: data, resourceFork: resource, finderInfo: info,
                createdAt: Date(timeIntervalSince1970: Double(before.st_birthtimespec.tv_sec)),
                modifiedAt: Date(timeIntervalSince1970: Double(before.st_mtimespec.tv_sec)),
                locked: before.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0
            ))
        }
        return files
    }

    /// Persists only a verified NEW image. Existing outputs, including the original, are refused.
    public static func addFiles(_ urls: [URL], to volume: HFSVolume, directoryID: UInt32 = 2,
                                savingTo output: URL) throws -> HFSVolume {
        guard output.isFileURL else { throw MediaError.message("Output must be a local file URL") }
        let files = try readFiles(urls, maximumTotalBytes: volume.sectorData.count)
        let image = try volume.addingFiles(files, to: directoryID)
        try MediaIO.create(image, at: output)
        guard try MediaIO.readImage(output) == image else {
            throw MediaError.message("Saved image read-back failed. Original image unchanged; inspect the new output before using it.")
        }
        return try HFSVolume(data: image)
    }

    private static func attribute(_ name: String, fd: Int32, maximumSize: Int) throws -> Data? {
        let length = fgetxattr(fd, name, nil, 0, 0, 0)
        if length < 0 {
            if errno == ENOATTR { return nil }
            throw MediaIO.posix("query imported \(name)")
        }
        guard length <= maximumSize else {
            throw MediaError.message("Imported \(name) exceeds image capacity or its expected size")
        }
        var data = Data(count: length)
        let count = data.withUnsafeMutableBytes {
            fgetxattr(fd, name, $0.baseAddress, length, 0, 0)
        }
        guard count >= 0 else { throw MediaIO.posix("read imported \(name)") }
        guard count == length else { throw MediaError.message("Imported \(name) changed while reading") }
        return data
    }
}
