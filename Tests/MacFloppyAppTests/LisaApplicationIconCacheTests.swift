import Foundation
import XCTest
@testable import MacFloppyApp

final class LisaApplicationIconCacheTests: XCTestCase {
    @MainActor
    func testCacheCountTracksStoredIconsAndClearPreservesOtherFiles() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacFloppy-icon-cache-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock {
            if FileManager.default.fileExists(atPath: directory.path) {
                try FileManager.default.removeItem(at: directory)
            }
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let unrelatedFile = directory.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: unrelatedFile)

        let cache = LisaApplicationIconCache(directory: directory)
        try cache.refreshCount()
        XCTAssertEqual(cache.cachedIconCount, 0)

        try cache.store(Data([1, 2, 3]), forApplication: "LisaCalc")
        XCTAssertEqual(cache.cachedIconCount, 1)
        try cache.store(Data([4, 5]), forApplication: "LisaWrite")
        XCTAssertEqual(cache.cachedIconCount, 2)

        try cache.clear()

        XCTAssertEqual(cache.cachedIconCount, 0)
        XCTAssertNil(try cache.data(forApplication: "LisaCalc"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelatedFile.path))
    }

    @MainActor
    func testMissingCacheDirectoryIsEmptyAndCanBeCleared() throws {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("MacFloppy-icon-cache-\(UUID().uuidString)", isDirectory: true)
        let cache = LisaApplicationIconCache(directory: directory)

        try cache.refreshCount()
        XCTAssertEqual(cache.cachedIconCount, 0)
        try cache.clear()
        XCTAssertEqual(cache.cachedIconCount, 0)
    }
}
