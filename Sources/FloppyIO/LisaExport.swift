import Foundation
import HFSCore

public enum ReadOnlyExport {
    public static func nativeName(for entry: ReadOnlyEntry) -> String {
        let name = entry.name.replacingOccurrences(of: "/", with: ":")
        return name == "." || name == ".." ? "_" + name : name
    }

    public static func export(_ volume: any ReadOnlyDiskVolume, to destination: URL) throws {
        try export(volume, entries: volume.entries,
                   roots: Set(volume.entries.filter { $0.parentID == 0 }.map(\.id)), to: destination)
    }

    /// Exports selected items at the destination root, including folder contents.
    public static func exportItems(_ volume: any ReadOnlyDiskVolume, ids: Set<Int>, to destination: URL) throws {
        let entriesByID = Dictionary(uniqueKeysWithValues: volume.entries.map { ($0.id, $0) })
        guard !ids.isEmpty, ids.allSatisfy({ entriesByID[$0] != nil }) else {
            throw MediaError.message("Select one or more valid files or folders to export.")
        }
        guard ids.allSatisfy({ entriesByID[$0]?.isExtractable == true }) else {
            throw MediaError.message("A selected Desktop object has no backing file to export.")
        }
        var roots = Set<Int>()
        for id in ids {
            guard let entry = entriesByID[id] else {
                throw MediaError.message("Selected item is missing.")
            }
            var parent = entry.parentID
            var hasSelectedAncestor = false
            while parent != 0 {
                if ids.contains(parent) { hasSelectedAncestor = true; break }
                guard let ancestor = entriesByID[parent] else {
                    throw MediaError.message("Invalid directory hierarchy")
                }
                parent = ancestor.parentID
            }
            if !hasSelectedAncestor { roots.insert(id) }
        }
        let entries = try descendants(in: volume, roots: roots, entriesByID: entriesByID)
        try export(volume, entries: entries, roots: roots, to: destination)
    }

    /// Exports one file or folder directly to the promised destination.
    public static func exportItem(_ volume: any ReadOnlyDiskVolume, id: Int, to destination: URL) throws {
        let entriesByID = Dictionary(uniqueKeysWithValues: volume.entries.map { ($0.id, $0) })
        guard let entry = entriesByID[id] else { throw MediaError.message("Selected item is missing.") }
        guard entry.isExtractable else {
            throw MediaError.message("This Desktop object has no backing file to export.")
        }
        if entry.isDirectory {
            let entries = try descendants(in: volume, roots: [id], entriesByID: entriesByID)
                .filter { $0.id != id }
            let roots = Set(entries.filter { $0.parentID == id }.map(\.id))
            try export(volume, entries: entries, roots: roots, to: destination)
        } else {
            let staging = destination.deletingLastPathComponent()
                .appendingPathComponent(".macfloppy-export-\(UUID().uuidString)")
            try MediaIO.create(volume.data(for: entry), at: staging)
            do {
                try FileManager.default.moveItem(at: staging, to: destination)
            } catch {
                let failure = error
                do { try FileManager.default.removeItem(at: staging) }
                catch { throw MediaError.message("\(failure); cleanup failed for \(staging.path): \(error)") }
                throw failure
            }
        }
    }

    private static func descendants(in volume: any ReadOnlyDiskVolume, roots: Set<Int>,
                                    entriesByID: [Int: ReadOnlyEntry]) throws -> [ReadOnlyEntry] {
        try volume.entries.filter { entry in
            var id = entry.id
            while id != 0 {
                if roots.contains(id) { return true }
                guard let ancestor = entriesByID[id] else {
                    throw MediaError.message("Invalid directory hierarchy")
                }
                id = ancestor.parentID
            }
            return false
        }
    }

    private static func export(_ volume: any ReadOnlyDiskVolume, entries: [ReadOnlyEntry], roots: Set<Int>,
                               to destination: URL) throws {
        let manager = FileManager.default
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".macfloppy-export-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: staging, withIntermediateDirectories: false)
        do {
            var directories: [Int: URL] = [0: staging]
            var pending = entries.filter(\.isExtractable)
            while !pending.isEmpty {
                let ready = pending.filter { roots.contains($0.id) || directories[$0.parentID] != nil }
                guard !ready.isEmpty else { throw MediaError.message("Invalid directory hierarchy") }
                for entry in ready {
                    guard let parent = roots.contains(entry.id) ? staging : directories[entry.parentID] else {
                        throw MediaError.message("Missing parent directory")
                    }

                    let url = parent.appendingPathComponent(nativeName(for: entry), isDirectory: entry.isDirectory)
                    guard !manager.fileExists(atPath: url.path) else {
                        throw MediaError.message("Export name collision at \(url.path); no files were overwritten")
                    }
                    if entry.isDirectory {
                        try manager.createDirectory(at: url, withIntermediateDirectories: false)
                        directories[entry.id] = url
                    } else {
                        try MediaIO.create(volume.data(for: entry), at: url)
                    }
                }

                let ids = Set(ready.map(\.id))
                pending.removeAll { ids.contains($0.id) }
            }
            try manager.moveItem(at: staging, to: destination)
        } catch {
            let failure = error
            do { try manager.removeItem(at: staging) }
            catch { throw MediaError.message("\(failure); cleanup failed for \(staging.path): \(error)") }
            throw failure
        }
    }
}

public typealias LisaExport = ReadOnlyExport
