import XCTest
import HFSCore
@testable import MacFloppyApp

final class LisaBlankImageFlowTests: XCTestCase {
    @MainActor
    func testNewImageFlowCreatesLisaOS2And3Images() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        for (format, expectedVersion) in [(4, 2), (5, 3)] {
            let destination = directory.appendingPathComponent("Lisa OS \(expectedVersion).image")
            let model = Model()
            model.showReadOnlyWarnings = { _ in }
            model.createImage(at: destination, name: "Untitled", format: format)

            for _ in 0..<500 where model.busy {
                try await Task.sleep(for: .milliseconds(10))
            }

            XCTAssertFalse(model.busy)
            XCTAssertNil(model.error)
            let image = try Data(contentsOf: destination)
            XCTAssertEqual(try LisaVolume(data: image).version, expectedVersion)
            XCTAssertEqual(model.lisaDesktopVolume?.formatDescription, "Lisa OS \(expectedVersion)")
        }
    }

    @MainActor
    func testNewImageFlowRestoresLisaDocumentPackagesWhenSamplesProvided() async throws {
        guard let path = ProcessInfo.processInfo.environment["MACFLOPPY_LISA_DESKTOP_SAMPLES"] else {
            throw XCTSkip("Set MACFLOPPY_LISA_DESKTOP_SAMPLES to the Lisa snapshot folder.")
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let source = URL(fileURLWithPath: path).appendingPathComponent("04-trash.dc42")
        let sourceImage = try Data(contentsOf: source)
        let sourceVolume = try LisaVolume(data: sourceImage)
        let sourceDesktop = try XCTUnwrap(try LisaDesktopVolume(volume: sourceVolume))
        let document = try XCTUnwrap(sourceDesktop.entries.first { entry in
            if let icon = sourceDesktop.icons[entry.id], case .document = icon { return true }
            return false
        })
        let snapshot = try LisaVolume.snapshotDesktopDocument(in: sourceImage, entryID: document.id)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let package = directory.appendingPathComponent("\(document.name).macfloppylisa")
        try encoder.encode(LisaClipboard(items: [snapshot])).write(to: package)

        let output = directory.appendingPathComponent("Lisa OS \(sourceVolume.version).image")
        let model = Model()
        model.showReadOnlyWarnings = { _ in }
        model.createImage(at: output, name: "Untitled",
                          format: sourceVolume.version == 2 ? 4 : 5,
                          importing: [package])
        for _ in 0..<500 where model.busy {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertFalse(model.busy)
        XCTAssertNil(model.error)
        let result = try LisaVolume(data: Data(contentsOf: output))
        let desktop = try XCTUnwrap(try LisaDesktopVolume(volume: result))
        XCTAssertTrue(desktop.entries.contains { $0.name == document.name })
    }
}
