import Combine
import CryptoKit
import Foundation

@MainActor
final class LisaApplicationIconCache: ObservableObject {
    private static let maximumIconBytes = 4096
    private let directory: URL?

    @Published private(set) var cachedIconCount = 0

    static let shared = LisaApplicationIconCache()

    init(directory: URL? = nil) {
        if let directory {
            self.directory = directory
        } else {
            self.directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
                .appendingPathComponent(Bundle.main.bundleIdentifier ?? "MacFloppy", isDirectory: true)
                .appendingPathComponent("LisaApplicationIcons", isDirectory: true)
        }
    }

    func data(forApplication name: String) throws -> Data? {
        guard let url = fileURL(forApplication: name) else {
            throw LisaApplicationIconCacheError.unavailable
        }
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
        guard values.isRegularFile == true,
              let size = values.fileSize,
              size <= Self.maximumIconBytes else {
            throw LisaApplicationIconCacheError.invalidData
        }
        let data = try Data(contentsOf: url)
        guard data.count == size else {
            throw LisaApplicationIconCacheError.invalidData
        }
        return data
    }

    func store(_ data: Data, forApplication name: String) throws {
        guard data.count <= Self.maximumIconBytes else {
            throw LisaApplicationIconCacheError.invalidData
        }
        guard let directory, let url = fileURL(forApplication: name) else {
            throw LisaApplicationIconCacheError.unavailable
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
        try refreshCount()
    }

    func refreshCount() throws {
        var count = 0
        for url in try iconURLs() {
            let values = try url.resourceValues(forKeys: [.isRegularFileKey])
            if values.isRegularFile == true { count += 1 }
        }
        cachedIconCount = count
    }

    func clear() throws {
        let urls = try iconURLs()
        do {
            for url in urls {
                let values = try url.resourceValues(forKeys: [.isRegularFileKey])
                guard values.isRegularFile == true else { continue }
                try FileManager.default.removeItem(at: url)
            }
        } catch {
            let clearError = error
            try refreshCount()
            throw clearError
        }
        try refreshCount()
    }

    private func fileURL(forApplication name: String) -> URL? {
        guard let directory else { return nil }
        let normalizedName = name.precomposedStringWithCanonicalMapping.lowercased()
        let digest = SHA256.hash(data: Data(normalizedName.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return directory.appendingPathComponent(digest).appendingPathExtension("lisaicon")
    }

    private func iconURLs() throws -> [URL] {
        guard let directory else { throw LisaApplicationIconCacheError.unavailable }
        do {
            return try FileManager.default.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            ).filter { $0.pathExtension == "lisaicon" }
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return []
        }
    }
}

enum LisaApplicationIconCacheError: Error {
    case unavailable
    case invalidData
}
