import Foundation
import Darwin
import HFSCore

public enum HFSExport {
    /// Creates a new tree; never merges with or overwrites an existing destination.
    public static func export(_ volume: HFSVolume, to destination: URL) throws {
        let manager = FileManager.default
        let parent = destination.deletingLastPathComponent()
        let staging = parent.appendingPathComponent(".macfloppy-export-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            var paths: [UInt32: URL] = [2: staging]
            var pending = volume.entries.filter { $0.id != 2 }
            while !pending.isEmpty {
                let ready = pending.filter { paths[$0.parentID] != nil }
                guard !ready.isEmpty else { throw MediaError.message("Invalid catalog hierarchy") }
                for entry in ready {
                    guard let directory = paths[entry.parentID] else { throw HFSError.notFound(entry.parentID) }
                    var name = entry.name.replacingOccurrences(of: "/", with: ":")
                    if name == "." || name == ".." { name = "_" + name }
                    let url = directory.appendingPathComponent(name, isDirectory: entry.isDirectory)
                    guard !manager.fileExists(atPath: url.path) else {
                        throw MediaError.message("Export name collision at \(url.path); no files were overwritten")
                    }
                    if entry.isDirectory {
                        try manager.createDirectory(at: url, withIntermediateDirectories: false)
                        paths[entry.id] = url
                    } else {
                        try MediaIO.create(volume.data(for: entry), at: url)
                        let resource = try volume.data(for: entry, fork: .resource)
                        if !resource.isEmpty { try setAttribute("com.apple.ResourceFork", data: resource, at: url) }
                    }
                    try setAttribute("com.apple.FinderInfo", data: entry.finderInfo, at: url)
                }
                let ids = Set(ready.map(\.id))
                pending.removeAll { ids.contains($0.id) }
            }
            // Apply dates after children so directory modification dates survive extraction.
            for entry in volume.entries {
                let url: URL
                if entry.isDirectory {
                    guard let directory = paths[entry.id] else { throw HFSError.notFound(entry.id) }
                    url = directory
                } else {
                    guard let parent = paths[entry.parentID] else { throw HFSError.notFound(entry.parentID) }
                    var name = entry.name.replacingOccurrences(of: "/", with: ":")
                    if name == "." || name == ".." { name = "_" + name }
                    url = parent.appendingPathComponent(name)
                }
                try manager.setAttributes([.creationDate: entry.createdAt, .modificationDate: entry.modifiedAt],
                                          ofItemAtPath: url.path)
            }
            guard let root = volume.entries.first(where: { $0.id == 2 }) else { throw HFSError.notFound(2) }
            try setAttribute("com.apple.FinderInfo", data: root.finderInfo, at: staging)
            try manager.moveItem(at: staging, to: destination)
        } catch {
            let failure = error
            do { try manager.removeItem(at: staging) }
            catch { throw MediaError.message("\(failure); cleanup failed for \(staging.path): \(error)") }
            throw failure
        }
    }

    private static func setAttribute(_ name: String, data: Data, at url: URL) throws {
        let result = data.withUnsafeBytes {
            setxattr(url.path, name, $0.baseAddress, data.count, 0, XATTR_NOFOLLOW)
        }
        guard result == 0 else { throw MediaIO.posix("preserve \(name)") }
    }
}
