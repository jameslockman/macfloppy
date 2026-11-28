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
            let file = try readFile(fd, selected: selected, name: url.lastPathComponent, remaining: &remaining)
            var current = stat()
            guard lstat(url.path, &current) == 0 else {
                throw MediaIO.posix("recheck import source")
            }
            guard current.st_dev == selected.st_dev, current.st_ino == selected.st_ino,
                  current.st_mode & S_IFMT == S_IFREG else {
                throw MediaError.message("Import source changed while reading; no image saved: \(url.lastPathComponent)")
            }
            files.append(file)
        }
        return files
    }

    private indirect enum Item {
        case file(HFSFileToImport)
        case folder(name: String, info: Data, created: Date, modified: Date, children: [Item])
    }

    /// Reads an entire drop before applying any changes to the in-memory image.
    public static func addingItems(_ urls: [URL], to volume: HFSVolume, directoryID: UInt32 = 2) throws -> Data {
        guard !urls.isEmpty, urls.allSatisfy(\.isFileURL) else {
            throw MediaError.message("Choose at least one local file or folder")
        }
        var remaining = volume.sectorData.count
        var itemCount = 0
        let items = try urls.map {
            try readItem(parentFD: AT_FDCWD, path: $0.path, name: $0.lastPathComponent,
                         depth: 0, remaining: &remaining, itemCount: &itemCount)
        }
        var current = volume
        var image: Data?
        func add(_ items: [Item], parent: UInt32, parentDate: Date) throws {
            var files: [HFSFileToImport] = []
            func flushFiles() throws {
                if !files.isEmpty {
                    let result = try current.addingFiles(files, to: parent, parentModifiedAt: parentDate)
                    current = try HFSVolume(data: result)
                    image = result
                    files.removeAll()
                }
            }
            for item in items {
                switch item {
                case .file(let file): files.append(file)
                case .folder(let name, let info, let created, let modified, let children):
                    try flushFiles()
                    let previousIDs = Set(current.entries.map(\.id))
                    let result = try current.addingFolder(name: name, to: parent,
                                                          finderInfo: info, createdAt: created,
                                                          folderModifiedAt: modified, parentModifiedAt: parentDate)
                    current = try HFSVolume(data: result)
                    image = result
                    guard let folder = current.entries.first(where: { $0.isDirectory && !previousIDs.contains($0.id) }) else {
                        throw MediaError.message("Imported folder is missing from the image")
                    }
                    try add(children, parent: folder.id, parentDate: modified)
                }
            }
            try flushFiles()
        }
        try add(items, parent: directoryID, parentDate: Date())
        guard let image else { throw MediaError.message("No items were imported") }
        return image
    }

    private static func readItem(parentFD: Int32, path: String, name: String, depth: Int,
                                 remaining: inout Int, itemCount: inout Int) throws -> Item {
        itemCount += 1
        guard depth <= 128, itemCount <= 65_535 else {
            throw MediaError.message("Folder hierarchy is too deep or contains too many items")
        }
        var selected = stat()
        guard fstatat(parentFD, path, &selected, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw MediaIO.posix("inspect import source")
        }
        let kind = selected.st_mode & S_IFMT
        guard kind == S_IFREG || kind == S_IFDIR else {
            throw MediaError.message("Import refuses symbolic links and special files: \(name)")
        }
        let fd = openat(parentFD, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | (kind == S_IFDIR ? O_DIRECTORY : 0))
        guard fd >= 0 else { throw MediaIO.posix("open import source") }
        defer { close(fd) }
        let item: Item
        if kind == S_IFREG {
            item = .file(try readFile(fd, selected: selected, name: name, remaining: &remaining))
        } else {
            var before = stat()
            guard fstat(fd, &before) == 0 else { throw MediaIO.posix("inspect import folder") }
            guard before.st_mode & S_IFMT == S_IFDIR, before.st_dev == selected.st_dev,
                  before.st_ino == selected.st_ino else {
                throw MediaError.message("Import folder changed identity: \(name)")
            }
            guard before.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) == 0 else {
                throw MediaError.message("Locked folders cannot be imported without losing their lock: \(name)")
            }
            let info = try attribute("com.apple.FinderInfo", fd: fd, maximumSize: 32)
                ?? Data(repeating: 0, count: 32)
            guard info.count == 32 else { throw MediaError.message("Folder FinderInfo must contain exactly 32 bytes") }
            if let resource = try attribute("com.apple.ResourceFork", fd: fd, maximumSize: remaining), !resource.isEmpty {
                throw MediaError.message("Folder resource forks cannot be represented in classic HFS: \(name)")
            }
            let copy = dup(fd)
            guard copy >= 0 else { throw MediaIO.posix("read import folder") }
            guard let stream = fdopendir(copy) else {
                close(copy)
                throw MediaIO.posix("read import folder")
            }
            var names: [String] = []
            errno = 0
            while let entry = readdir(stream) {
                let child = withUnsafePointer(to: &entry.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) {
                        String(validatingCString: $0)
                    }
                }
                guard let child else {
                    closedir(stream)
                    throw MediaError.message("Folder contains a filename that is not valid UTF-8: \(name)")
                }
                if child != "." && child != ".." {
                    names.append(child)
                    guard names.count + itemCount <= 65_535 else {
                        closedir(stream)
                        throw MediaError.message("Folder hierarchy contains too many items")
                    }
                }
                errno = 0
            }
            let readError = errno
            closedir(stream)
            guard readError == 0 else { throw MediaError.message("Read import folder: \(String(cString: strerror(readError)))") }
            let children = try names.sorted().map {
                try readItem(parentFD: fd, path: $0, name: $0, depth: depth + 1,
                             remaining: &remaining, itemCount: &itemCount)
            }
            var after = stat()
            guard fstat(fd, &after) == 0 else { throw MediaIO.posix("recheck import folder") }
            guard unchanged(before, after) else {
                throw MediaError.message("Import folder changed while reading: \(name)")
            }
            item = .folder(name: name.replacingOccurrences(of: ":", with: "/"), info: info,
                           created: Date(timeIntervalSince1970: Double(before.st_birthtimespec.tv_sec)),
                           modified: Date(timeIntervalSince1970: Double(before.st_mtimespec.tv_sec)), children: children)
        }
        var current = stat()
        guard fstatat(parentFD, path, &current, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw MediaIO.posix("recheck import source")
        }
        guard current.st_dev == selected.st_dev, current.st_ino == selected.st_ino,
              current.st_mode & S_IFMT == kind else {
            throw MediaError.message("Import source changed identity while reading: \(name)")
        }
        return item
    }

    private static func unchanged(_ before: stat, _ after: stat) -> Bool {
        before.st_size == after.st_size && before.st_flags == after.st_flags &&
        before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
        before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec &&
        before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec &&
        before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec
    }

    private static func readFile(_ fd: Int32, selected: stat, name: String,
                                 remaining: inout Int) throws -> HFSFileToImport {
        var before = stat()
        guard fstat(fd, &before) == 0 else { throw MediaIO.posix("inspect opened import source") }
        guard before.st_mode & S_IFMT == S_IFREG, before.st_dev == selected.st_dev,
              before.st_ino == selected.st_ino, before.st_size >= 0, before.st_size <= remaining else {
            throw MediaError.message("Import source changed identity or its data fork exceeds image capacity: \(name)")
        }
        let data = try MediaIO.read(fd, count: Int(before.st_size))
        remaining -= data.count
        let resource = try attribute("com.apple.ResourceFork", fd: fd, maximumSize: remaining) ?? Data()
        remaining -= resource.count
        let info = try attribute("com.apple.FinderInfo", fd: fd, maximumSize: 32)
            ?? Data(repeating: 0, count: 32)
        guard info.count == 32 else { throw MediaError.message("FinderInfo must contain exactly 32 bytes") }
        var after = stat()
        guard fstat(fd, &after) == 0 else { throw MediaIO.posix("recheck import source") }
        guard unchanged(before, after) else {
            throw MediaError.message("Import source changed while reading; no image saved: \(name)")
        }
        return HFSFileToImport(name: name.replacingOccurrences(of: ":", with: "/"),
                               dataFork: data, resourceFork: resource, finderInfo: info,
                               createdAt: Date(timeIntervalSince1970: Double(before.st_birthtimespec.tv_sec)),
                               modifiedAt: Date(timeIntervalSince1970: Double(before.st_mtimespec.tv_sec)),
                               locked: before.st_flags & UInt32(UF_IMMUTABLE | SF_IMMUTABLE) != 0)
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
